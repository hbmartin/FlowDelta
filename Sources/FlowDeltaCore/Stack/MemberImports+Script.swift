import Foundation
import SwiftTreeSitter
import TreeSitterJavaScript
import TreeSitterTSX
import TreeSitterTypeScript

package struct ScriptModuleFacts: Sendable {
    enum Scope: Sendable {
        case ambient, module, uncertain
    }

    package enum ImportKind: Hashable, Sendable {
        case esModule, typeOnly, wholeRequire, destructuredRequire, requireProperty
    }

    package struct ImportBinding: Equatable, Sendable {
        package let module: String
        package let name: String?
        package let kind: ImportKind
    }

    var scope: Scope = .ambient
    package var imports: [(MemberModuleImport, ImportKind)] = []
    package var importBindings: [String: ImportBinding] = [:]
    private var typeImportBindings: [String: ImportBinding] = [:]
    var explicitLocalExportNames: Set<String> = []
    var reexports: [MemberModuleImport] = []
    package var localExports: [String: String] = [:]
    package var commonJSExport: String?
    package var commonJSProperties: [String: String] = [:]
    var globalRanges: [Range<Int>] = []

    var activeImports: [MemberModuleImport] {
        imports.compactMap { statement, kind in
            if statement.names.isEmpty, statement.namespaces.isEmpty {
                return statement
            }
            var active = statement
            active.names = statement.names.filter {
                typeBinding($0.key) == ImportBinding(module: statement.module, name: $0.value, kind: kind)
            }
            active.namespaces = statement.namespaces.filter {
                typeBinding($0) == ImportBinding(module: statement.module, name: nil, kind: kind)
            }
            return active.names.isEmpty && active.namespaces.isEmpty ? nil : active
        }
    }

    private func typeBinding(_ local: String) -> ImportBinding? {
        typeImportBindings[local] ?? importBindings[local]
    }

    mutating func recordImport(_ entry: (MemberModuleImport, ImportKind)) {
        let (statement, kind) = entry
        imports.append(entry)
        var bindings = statement.names.mapValues { ImportBinding(module: statement.module, name: $0, kind: kind) }
        for local in statement.namespaces {
            bindings[local] = ImportBinding(module: statement.module, name: nil, kind: kind)
        }
        if kind == .typeOnly {
            typeImportBindings.merge(bindings) { _, latest in latest }
        } else {
            importBindings.merge(bindings) { _, latest in latest }
        }
    }

    var exportSurface: (reexports: [MemberModuleImport], localNames: Set<String>, localExports: [String: String]) {
        var routes = reexports
        var locals = localExports
        for (exported, local) in localExports.sorted(by: { $0.key < $1.key }) {
            guard let binding = typeBinding(local), binding.kind == .esModule || binding.kind == .typeOnly else {
                continue
            }
            locals[exported] = nil
            if let name = binding.name {
                routes.append(MemberModuleImport(module: binding.module, names: [exported: name]))
            } else {
                routes.append(MemberModuleImport(module: binding.module, namespaces: [exported]))
            }
        }
        return (routes, explicitLocalExportNames, locals)
    }

    var isModule: Bool {
        scope == .module
    }
}

package extension MemberImports {
    static func scriptReexports(
        in text: String, language: SourceLanguage, path: String
    ) -> [MemberModuleImport] {
        guard text.contains("export") else { return [] }
        return scriptModuleFacts(in: text, language: language, path: path)?.exportSurface.reexports ?? []
    }

    static func scriptExportSurface(
        in text: String, language: SourceLanguage, path: String
    ) -> (reexports: [MemberModuleImport], localNames: Set<String>, localExports: [String: String]) {
        scriptModuleFacts(in: text, language: language, path: path)?.exportSurface ?? ([], [], [:])
    }

    internal static func scriptModuleFacts(
        in text: String,
        language: SourceLanguage,
        path: String
    ) -> ScriptModuleFacts? {
        let declaration = [".d.ts", ".d.cts", ".d.mts"].contains(where: path.lowercased().hasSuffix)
        guard declaration || hasScriptModuleSyntax(in: text) else { return ScriptModuleFacts() }
        guard let parser = scriptParser(language: language, path: path),
              let root = parser.parse(text)?.rootNode
        else { return nil }
        return ScriptModuleSyntax(text: text, language: language, path: path).facts(from: root)
    }

    /// Populate a snapshot's facts from the tree its caller has already parsed.
    static func recordScriptModuleFacts(for snapshot: SourceSnapshot, from root: Node) {
        snapshot.scriptFactsCache?.facts {
            ScriptModuleSyntax(text: snapshot.text, language: snapshot.language, path: snapshot.path).facts(from: root)
        }
    }

    fileprivate static func scriptParser(language: SourceLanguage, path: String) -> Parser? {
        let grammar: Language
        switch language {
        case .javascript:
            grammar = Language(language: tree_sitter_javascript())
        case .typescript where path.lowercased().hasSuffix(".tsx"):
            grammar = Language(language: tree_sitter_tsx())
        case .typescript:
            grammar = Language(language: tree_sitter_typescript())
        case .swift, .python, .go:
            return nil
        }
        let parser = Parser()
        do {
            try parser.setLanguage(grammar)
        } catch {
            return nil
        }
        return parser
    }

    private static func hasScriptModuleSyntax(in text: String) -> Bool {
        ["import", "export", "require", "global", "module"].contains { text.contains($0) }
    }

    /// Repository-relative paths for a local script module, using the same stems as member visibility.
    static func scriptCandidatePaths(for module: String, importedBy path: String) -> [String] {
        (scriptModuleStems(for: module, importedBy: path) ?? []).flatMap { stem in
            scriptExtensions.map { stem + $0 }
        }
    }

    static func scriptStem(of path: String) -> String {
        stem(of: path, extensions: scriptExtensions)
    }

    static func scriptModuleStems(for module: String, importedBy path: String) -> [String]? {
        guard module == "." || module == ".." || module.hasPrefix("./") || module.hasPrefix("../") else { return nil }
        let stem = scriptStem(of: module)
        var components = directory(of: path).split(separator: "/")
        for part in stem.split(separator: "/") where part != "." {
            if part == ".." {
                guard !components.isEmpty else { return [] }
                components.removeLast()
            } else {
                components.append(part)
            }
        }
        let path = components.joined(separator: "/")
        return path.isEmpty ? ["index"] : [path, path + "/index"]
    }
}

/// Module facts belong to a source snapshot, including unsuccessful or empty reads.
final class ScriptFactsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: ScriptModuleFacts?

    @discardableResult
    func facts(compute: () -> ScriptModuleFacts?) -> ScriptModuleFacts {
        lock.lock()
        defer { lock.unlock() }
        if let cached {
            return cached
        }
        let result = compute() ?? ScriptModuleFacts(scope: .uncertain)
        cached = result
        return result
    }
}

struct ScriptModuleSyntax {
    let text: String
    let language: SourceLanguage
    let path: String
    private static let statementLimit = 4000

    func facts(from root: Node) -> ScriptModuleFacts {
        var facts = ScriptModuleFacts(scope: root.hasError ? .uncertain : .ambient)
        for node in namedChildren(of: root) {
            readModuleStatement(node, into: &facts)
        }
        let commonJS = ScriptCommonJSAssignments.read(in: root, using: self)
        facts.commonJSExport = commonJS.root
        facts.commonJSProperties = commonJS.properties
        return facts
    }

    private func readModuleStatement(_ node: Node, into facts: inout ScriptModuleFacts) {
        switch node.nodeType {
        case "import_statement":
            facts.scope = .module
            for binding in readImports(node) {
                facts.recordImport(binding)
            }
        case "export_statement":
            readExport(node, into: &facts)
            if let declaration = node.child(byFieldName: "declaration") {
                for export in recoverExports(in: declaration, boundary: node) {
                    readExport(export, into: &facts)
                }
            }
        case "expression_statement":
            readRecoveredExpression(node, into: &facts)
        case "lexical_declaration", "variable_declaration":
            readVariableBindings(node, into: &facts)
        case "ambient_declaration":
            if !node.hasError, children(of: node).contains(where: { $0.nodeType == "global" }),
               let body = namedChildren(of: node).first(where: { $0.nodeType == "statement_block" })
            {
                facts.globalRanges.append(body.range.location ..< NSMaxRange(body.range))
            }
        default:
            for recovered in recoverExports(in: node) {
                readExport(recovered, into: &facts)
            }
        }
    }

    private func readRecoveredExpression(_ node: Node, into facts: inout ScriptModuleFacts) {
        if let expression = namedChildren(of: node).first, expression.nodeType == "assignment_expression",
           !expression.hasError, let pattern = expression.child(byFieldName: "left"),
           let value = expression.child(byFieldName: "right")
        {
            recordBinding(pattern, value: value, into: &facts)
        } else if let (export, normalized) = splitExport(node) {
            ScriptModuleSyntax(text: normalized, language: language, path: path).readExport(export, into: &facts)
        } else if let expression = namedChildren(of: node).first, expression.nodeType == "function_expression",
                  expression.child(byFieldName: "name") != nil
        {
            for export in recoverExports(in: expression, boundary: node) {
                readExport(export, into: &facts)
            }
        }
    }

    private func readImports(_ node: Node) -> [(MemberModuleImport, ScriptModuleFacts.ImportKind)] {
        guard !node.hasError, node.range.length <= Self.statementLimit else { return [] }
        let children = namedChildren(of: node)
        if let binding = children.first(where: { $0.nodeType == "import_require_clause" }),
           let module = literal(namedChildren(of: binding).last),
           let local = name(namedChildren(of: binding).first)
        {
            return [(MemberModuleImport(module: module, namespaces: [local]), .wholeRequire)]
        }
        guard let module = literal(node.child(byFieldName: "source")), !module.isEmpty else { return [] }
        if let clause = children.first(where: { $0.nodeType == "import_clause" }) {
            let imports = esImportBindings(in: clause, module: module, typeOnly: hasTypeModifier(node))
            if !imports.isEmpty {
                return imports
            }
        }
        return [(MemberModuleImport(module: module), .esModule)]
    }

    private func esImportBindings(
        in clause: Node, module: String, typeOnly: Bool
    ) -> [(MemberModuleImport, ScriptModuleFacts.ImportKind)] {
        typealias Kind = ScriptModuleFacts.ImportKind
        let statementKind: Kind = typeOnly ? .typeOnly : .esModule
        let empty = MemberModuleImport(module: module)
        var statements: [Kind: MemberModuleImport] = [:]
        for binding in namedChildren(of: clause) {
            switch binding.nodeType {
            case "identifier":
                if let local = name(binding) {
                    statements[statementKind, default: empty].names[local] = "default"
                }
            case "namespace_import":
                if let local = name(namedChildren(of: binding).last) {
                    statements[statementKind, default: empty].namespaces.insert(local)
                }
            case "named_imports":
                for specifier in namedChildren(of: binding) where specifier.nodeType == "import_specifier" {
                    guard let (local, original) = specifierNames(specifier) else { continue }
                    let kind: Kind = hasTypeModifier(specifier) ? .typeOnly : statementKind
                    if statements[kind, default: empty].names[local] == nil {
                        statements[kind, default: empty].names[local] = original
                    }
                }
            default:
                break
            }
        }
        return [Kind.esModule, .typeOnly].compactMap { kind in statements[kind].map { ($0, kind) } }
    }

    private func hasTypeModifier(_ node: Node) -> Bool {
        language == .typescript && children(of: node).contains { $0.nodeType == "type" && !$0.isNamed }
    }

    private func readExport(_ node: Node, into facts: inout ScriptModuleFacts) {
        facts.scope = .module
        let children = namedChildren(of: node)
        let clause = children.first { $0.nodeType == "export_clause" }
        if let source = literal(node.child(byFieldName: "source")) {
            guard node.range.length <= Self.statementLimit else { return }
            if let clause {
                let names = specifiers(clause, kind: "export_specifier")
                facts.reexports.append(MemberModuleImport(module: source, names: names))
            } else if let namespace = children.first(where: { $0.nodeType == "namespace_export" }),
                      let alias = name(namedChildren(of: namespace).last)
            {
                facts.reexports.append(MemberModuleImport(module: source, namespaces: [alias]))
            } else if self.children(of: node).contains(where: { $0.nodeType == "*" }) {
                facts.reexports.append(MemberModuleImport(module: source, importsAll: true))
            }
            return
        }
        guard !node.hasError else { return }
        if let clause, clause.range.length <= Self.statementLimit {
            let exports = specifiers(clause, kind: "export_specifier")
            facts.explicitLocalExportNames.formUnion(exports.keys)
            facts.localExports.merge(exports, uniquingKeysWith: { first, _ in first })
        } else if self.children(of: node).contains(where: { $0.nodeType == "default" }) {
            facts.explicitLocalExportNames.insert("default")
            let value = node.child(byFieldName: "value") ?? children.last
            let reference = value?.nodeType == "identifier" ? value : nil
            let declarationName = node.child(byFieldName: "declaration")?.child(byFieldName: "name")
            if let local = name(declarationName ?? reference) {
                facts.localExports["default"] = local
            }
        } else if let declaration = node.child(byFieldName: "declaration") {
            let declared = declaredNames(declaration)
            for name in declared {
                facts.explicitLocalExportNames.insert(name)
                facts.localExports[name] = name
            }
            readVariableBindings(declaration, into: &facts)
        }
    }

    private func specifiers(_ node: Node, kind: String) -> [String: String] {
        namedChildren(of: node).reduce(into: [:]) { names, binding in
            if binding.nodeType == kind, let (alias, original) = specifierNames(binding) {
                names[alias] = original
            }
        }
    }

    private func specifierNames(_ binding: Node) -> (alias: String, original: String)? {
        guard !binding.hasError,
              let original = name(binding.child(byFieldName: "name") ?? namedChildren(of: binding).first)
        else { return nil }
        let alias = name(binding.child(byFieldName: "alias") ?? namedChildren(of: binding).last) ?? original
        return (alias, original)
    }

    private func readVariableBindings(_ node: Node, into facts: inout ScriptModuleFacts) {
        guard node.nodeType == "lexical_declaration" || node.nodeType == "variable_declaration" else { return }
        for declaration in namedChildren(of: node) where declaration.nodeType == "variable_declarator" {
            guard !declaration.hasError, let pattern = declaration.child(byFieldName: "name"),
                  let value = declaration.child(byFieldName: "value")
            else { continue }
            recordBinding(pattern, value: value, into: &facts)
        }
    }

    private func recordBinding(_ pattern: Node, value: Node, into facts: inout ScriptModuleFacts) {
        for local in bindingNames(pattern) {
            facts.importBindings[local] = nil
        }
        if value.range.length <= Self.statementLimit, let binding = readRequire(pattern, value: value) {
            facts.recordImport(binding)
        }
    }

    private func declaredNames(_ node: Node) -> [String] {
        if node.nodeType == "lexical_declaration" || node.nodeType == "variable_declaration" {
            return namedChildren(of: node).compactMap { $0.child(byFieldName: "name") }.flatMap(bindingNames)
        }
        return name(node.child(byFieldName: "name")).map { [$0] } ?? []
    }

    private func bindingNames(_ node: Node) -> [String] {
        switch node.nodeType {
        case "identifier", "shorthand_property_identifier_pattern":
            name(node).map { [$0] } ?? []
        case "pair_pattern":
            node.child(byFieldName: "value").map(bindingNames) ?? []
        case "assignment_pattern", "object_assignment_pattern":
            node.child(byFieldName: "left").map(bindingNames) ?? []
        case "array_pattern", "object_pattern", "rest_pattern":
            namedChildren(of: node).flatMap(bindingNames)
        default:
            []
        }
    }

    private func readRequire(_ binding: Node, value: Node) -> (MemberModuleImport, ScriptModuleFacts.ImportKind)? {
        if let (object, property) = staticMember(value), let local = name(binding), let module = require(object) {
            return (MemberModuleImport(module: module, names: [local: property]), .requireProperty)
        }
        guard let module = require(value) else { return nil }
        if let local = name(binding) {
            return (MemberModuleImport(module: module, namespaces: [local]), .wholeRequire)
        }
        guard binding.nodeType == "object_pattern" else { return nil }
        let names = namedChildren(of: binding).reduce(into: [String: String]()) { names, child in
            if child.nodeType == "pair_pattern", let key = name(child.child(byFieldName: "key")),
               let local = name(child.child(byFieldName: "value"))
            {
                names[local] = key
            } else if child.nodeType == "shorthand_property_identifier_pattern", let local = name(child) {
                names[local] = local
            }
        }
        return (MemberModuleImport(module: module, names: names), .destructuredRequire)
    }

    private func require(_ value: Node?) -> String? {
        guard let value, value.nodeType == "call_expression", name(value.child(byFieldName: "function")) == "require",
              let arguments = value.child(byFieldName: "arguments")
        else { return nil }
        let values = namedChildren(of: arguments)
        return values.count == 1 ? literal(values.first) : nil
    }

    private func splitExport(_ node: Node) -> (Node, String)? {
        guard let keyword = namedChildren(of: node).first, name(keyword) == "export",
              let span = Range(keyword.range, in: text)
        else { return nil }
        let (clause, lineBreak) = trivia(in: text[span.upperBound...].prefix(Self.statementLimit))
        let first = clause.prefix(while: MemberImports.isNameCharacter)
        guard lineBreak, clause.first == "{" || clause.first == "*" || Self.splitExportWords.contains(String(first)),
              let parser = MemberImports.scriptParser(language: language, path: path)
        else { return nil }
        let normalized = "export " + clause
        guard let root = parser.parse(normalized)?.rootNode,
              let export = namedChildren(of: root).first, export.nodeType == "export_statement",
              !export.hasError || isRecoverableTypeStar(export, text: normalized)
        else { return nil }
        return (export, normalized)
    }

    private static let splitExportWords: Set<String> = [
        "abstract", "async", "class", "const", "declare", "default", "enum", "function", "interface", "let",
        "namespace", "type", "var"
    ]

    private func isRecoverableTypeStar(_ node: Node, text: String) -> Bool {
        guard let range = Range(node.range, in: text), text[range].hasPrefix("export type"),
              node.child(byFieldName: "source")?.hasError == false
        else { return false }
        return children(of: node).contains { $0.nodeType == "*" }
    }

    /// Recover complete exports directly inside a file-scope block with a missing closer.
    private func recoverExports(in node: Node, boundary: Node? = nil) -> [Node] {
        guard node.hasError, Self.recoverableBlockOwners.contains(node.nodeType ?? ""),
              let block = node.nodeType == "statement_block"
              ? node : node.child(byFieldName: "body") ?? node.child(byFieldName: "consequence"),
              block.nodeType == "statement_block", block.childCount > 0,
              let closer = block.child(at: block.childCount - 1), closer.nodeType == "}", closer.isMissing,
              let indent = lineIndent(of: boundary ?? node)
        else { return [] }
        return namedChildren(of: block).filter {
            $0.nodeType == "export_statement" && (!$0.hasError || isRecoverableTypeStar($0, text: text))
                && lineIndent(of: $0) == indent
        }
    }

    private static let recoverableBlockOwners: Set<String> = [
        "for_in_statement", "for_statement", "function_declaration", "function_expression",
        "generator_function_declaration", "if_statement", "statement_block", "while_statement"
    ]

    private func lineIndent(of node: Node) -> Substring? {
        guard let range = Range(node.range, in: text) else { return nil }
        let prefix = text[..<range.lowerBound]
        let lineStart = prefix.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let indent = prefix[lineStart...]
        return indent.allSatisfy { $0 == " " || $0 == "\t" } ? indent : nil
    }

    func namedChildren(of node: Node) -> [Node] {
        (0 ..< node.namedChildCount).compactMap { node.namedChild(at: $0) }.filter {
            $0.nodeType != "comment" && !$0.isMissing
        }
    }

    private func children(of node: Node) -> [Node] {
        (0 ..< node.childCount).compactMap { node.child(at: $0) }
    }

    func spelling(_ node: Node) -> Substring? {
        Range(node.range, in: text).map { text[$0] }
    }

    func name(_ node: Node?) -> String? {
        guard let node else { return nil }
        if node.nodeType == "string" {
            return literal(node)
        }
        guard let spelled = spelling(node), MemberReferences.isIdentifier(String(spelled)) else { return nil }
        return String(spelled)
    }

    func staticMember(_ node: Node) -> (object: Node, key: String)? {
        guard let object = node.child(byFieldName: "object") else { return nil }
        let key: String? = switch node.nodeType {
        case "member_expression": name(node.child(byFieldName: "property"))
        case "subscript_expression": literal(node.child(byFieldName: "index"))
        default: nil
        }
        return key.map { (object, $0) }
    }

    private func literal(_ node: Node?) -> String? {
        guard let node, node.nodeType == "string", !node.hasError, let str = spelling(node), str.count >= 2
        else { return nil }
        let contents = str.dropFirst().dropLast()
        if !contents.contains("\\") {
            return String(contents)
        }
        // Decode JSON-compatible escapes. Other escapes supply no module evidence.
        let value = str.first == "\""
            ? String(str)
            : "\"" + contents.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        return try? JSONDecoder().decode(String.self, from: Data(value.utf8))
    }

    private func trivia(in text: Substring) -> (rest: Substring, lineBreak: Bool) {
        var rest = text
        var lineBreak = false
        while let first = rest.first {
            if first.isWhitespace {
                lineBreak = lineBreak || first.isNewline
                rest = rest.dropFirst()
            } else if rest.hasPrefix("//") {
                rest = rest.drop(while: { !$0.isNewline })
            } else if rest.hasPrefix("/*") {
                let end = rest.dropFirst(2).range(of: "*/")?.upperBound ?? rest.endIndex
                lineBreak = lineBreak || rest[..<end].contains(where: \.isNewline)
                rest = rest[end...]
            } else {
                break
            }
        }
        return (rest, lineBreak)
    }

    func referenceEnds(after right: Node) -> Bool {
        guard let range = Range(right.range, in: text) else { return false }
        let (rest, lineBreak) = trivia(in: text[range.upperBound...])
        guard let next = rest.first, next != ";", next != "}" else { return true }
        guard lineBreak else { return false }
        // The grammar can recover by splitting a continuation onto a separate line.
        if rest.hasPrefix("++") || rest.hasPrefix("--") || next == "!" && !rest.hasPrefix("!=") {
            return true
        }
        guard !"(.[]\u{60}?+-*/%<>=!&^|,:".contains(next) else { return false }
        let word = rest.prefix(while: MemberImports.isNameCharacter)
        return !["in", "instanceof", "as", "satisfies"].contains(word)
    }
}
