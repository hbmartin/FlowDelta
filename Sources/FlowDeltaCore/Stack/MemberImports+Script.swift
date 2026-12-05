import Foundation
import SwiftTreeSitter
import TreeSitterJavaScript
import TreeSitterTSX
import TreeSitterTypeScript

package struct ScriptModuleFacts: Sendable {
    enum Scope: Sendable {
        case ambient, module, uncertain
    }

    package enum ImportKind: Equatable, Sendable {
        case esModule, wholeRequire, destructuredRequire, requireProperty
    }

    var scope: Scope = .ambient
    package var imports: [(MemberModuleImport, ImportKind)] = []
    var reexports: [MemberModuleImport] = []
    package var localExports: [String: String] = [:]
    package var commonJSExport: String?
    package var commonJSProperties: [String: String] = [:]
    var globalRanges: [Range<Int>] = []

    var isModule: Bool {
        scope == .module
    }
}

package extension MemberImports {
    static func scriptReexports(
        in text: String, language: SourceLanguage, path: String
    ) -> [MemberModuleImport] {
        guard text.contains("export") else { return [] }
        return scriptModuleFacts(in: text, language: language, path: path)?.reexports ?? []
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
        guard module == "." || module == ".." || module.hasPrefix("./") || module.hasPrefix("../") else { return [] }
        let stem = stem(of: module, extensions: scriptExtensions)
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
        let stems = path.isEmpty ? ["index"] : [path, path + "/index"]
        return stems.flatMap { stem in scriptExtensions.map { stem + $0 } }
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

private struct ScriptModuleSyntax {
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
            if let binding = readImport(node) {
                facts.imports.append(binding)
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
            facts.imports += namedChildren(of: node).compactMap(readRequire)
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
        if let (export, normalized) = splitExport(node) {
            ScriptModuleSyntax(text: normalized, language: language, path: path).readExport(export, into: &facts)
        } else if let expression = namedChildren(of: node).first, expression.nodeType == "function_expression",
                  expression.child(byFieldName: "name") != nil
        {
            for export in recoverExports(in: expression, boundary: node) {
                readExport(export, into: &facts)
            }
        }
    }

    private func readImport(_ node: Node) -> (MemberModuleImport, ScriptModuleFacts.ImportKind)? {
        guard !node.hasError, node.range.length <= Self.statementLimit else { return nil }
        let children = namedChildren(of: node)
        if let binding = children.first(where: { $0.nodeType == "import_require_clause" }),
           let module = literal(namedChildren(of: binding).last),
           let local = name(namedChildren(of: binding).first)
        {
            return (MemberModuleImport(module: module, namespaces: [local]), .wholeRequire)
        }
        guard let module = literal(node.child(byFieldName: "source")), !module.isEmpty else { return nil }
        var statement = MemberModuleImport(module: module)
        if let clause = children.first(where: { $0.nodeType == "import_clause" }) {
            for binding in namedChildren(of: clause) {
                switch binding.nodeType {
                case "identifier":
                    if let local = name(binding) {
                        statement.names[local] = "default"
                    }
                case "namespace_import":
                    if let local = name(namedChildren(of: binding).last) {
                        statement.namespaces.insert(local)
                    }
                case "named_imports":
                    statement.names.merge(
                        specifiers(binding, kind: "import_specifier"), uniquingKeysWith: { first, _ in first }
                    )
                default:
                    break
                }
            }
        }
        return (statement, .esModule)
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
            facts.localExports.merge(
                specifiers(clause, kind: "export_specifier"), uniquingKeysWith: { first, _ in first }
            )
        } else if self.children(of: node).contains(where: { $0.nodeType == "default" }),
                  let target = node.child(byFieldName: "declaration") ?? node.child(byFieldName: "value")
                  ?? children.last,
                  let local = name(target.child(byFieldName: "name") ?? target)
        {
            facts.localExports["default"] = local
        }
        if let declaration = node.child(byFieldName: "declaration"),
           declaration.nodeType == "lexical_declaration" || declaration.nodeType == "variable_declaration"
        {
            facts.imports += namedChildren(of: declaration).compactMap(readRequire)
        }
    }

    private func specifiers(_ node: Node, kind: String) -> [String: String] {
        namedChildren(of: node).reduce(into: [:]) { names, binding in
            guard binding.nodeType == kind, !binding.hasError,
                  let original = name(binding.child(byFieldName: "name") ?? namedChildren(of: binding).first)
            else { return }
            let alias = name(binding.child(byFieldName: "alias") ?? namedChildren(of: binding).last) ?? original
            names[alias] = original
        }
    }

    private func readRequire(_ node: Node) -> (MemberModuleImport, ScriptModuleFacts.ImportKind)? {
        guard node.nodeType == "variable_declarator", !node.hasError, node.range.length <= Self.statementLimit,
              let binding = node.child(byFieldName: "name"), let value = node.child(byFieldName: "value")
        else { return nil }
        if value.nodeType == "member_expression", let local = name(binding),
           let property = name(value.child(byFieldName: "property")),
           let module = require(value.child(byFieldName: "object"))
        {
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

private enum ScriptCommonJSAssignments {
    private enum Destination: Hashable {
        case module, property(String), alias(String)
    }

    private struct Write {
        let destination: Destination
        let local: String?
        let offset: Int
        let guaranteed: Bool
    }

    static func read(in root: Node, using syntax: ScriptModuleSyntax) -> (root: String?, properties: [String: String]) {
        guard syntax.text.contains("exports") else { return (nil, [:]) }
        var writes: [Write] = []
        var pending = [(root, true)]
        while let (node, direct) = pending.popLast() {
            if let assignment = write(in: node, direct: direct, using: syntax) {
                writes.append(assignment)
            }
            guard !opaqueNodes.contains(node.nodeType ?? "") else { continue }
            let guaranteed = direct && ["program", "statement_block", "expression_statement"]
                .contains(node.nodeType ?? "")
            pending.append(contentsOf: syntax.namedChildren(of: node).reversed().map { ($0, guaranteed) })
        }
        let module = writes.filter { $0.destination == .module }
        let root = module.count == 1 ? module.first?.local : nil
        let properties = writes.reduce(into: [String: [String?]]()) { properties, write in
            switch write.destination {
            case .module:
                break
            case let .property(name):
                let afterReplacement = module.isEmpty || module.count == 1
                    && module[0].guaranteed && module[0].offset < write.offset
                properties[name, default: []].append(afterReplacement ? write.local : nil)
            case let .alias(name):
                if module.isEmpty {
                    properties[name, default: []].append(write.local)
                }
            }
        }
        return (root, properties.compactMapValues { $0.count == 1 ? $0[0] : nil })
    }

    private static func write(in node: Node, direct: Bool, using syntax: ScriptModuleSyntax) -> Write? {
        guard node.nodeType == "assignment_expression" || node.nodeType == "augmented_assignment_expression",
              let left = node.child(byFieldName: "left"), let destination = destination(of: left, using: syntax)
        else { return nil }
        let right = node.child(byFieldName: "right")
        let guaranteed = direct && node.nodeType == "assignment_expression"
        let isDirectReference = guaranteed && right?.nodeType == "identifier"
            && right.map(syntax.referenceEnds(after:)) == true
        return Write(
            destination: destination,
            local: isDirectReference ? syntax.name(right) : nil,
            offset: node.range.location,
            guaranteed: guaranteed
        )
    }

    private static func destination(of left: Node, using syntax: ScriptModuleSyntax) -> Destination? {
        guard left.nodeType == "member_expression", let property = syntax.name(left.child(byFieldName: "property")),
              let object = left.child(byFieldName: "object")
        else { return nil }
        if syntax.name(object) == "module", property == "exports" {
            return .module
        }
        if syntax.spelling(object) == "module.exports" {
            return .property(property)
        }
        if syntax.name(object) == "exports" {
            return .alias(property)
        }
        return nil
    }

    private static let opaqueNodes: Set<String> = [
        "ERROR", "ambient_declaration", "arrow_function", "class", "class_declaration", "function_declaration",
        "function_expression", "generator_function", "generator_function_declaration", "jsx_element",
        "jsx_self_closing_element", "method_definition", "regex", "string", "template_string"
    ]
}
