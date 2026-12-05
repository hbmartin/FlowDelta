import Foundation
import SwiftTreeSitter
import TreeSitterJavaScript
import TreeSitterTSX
import TreeSitterTypeScript

struct ScriptModuleFacts {
    var reexports: [MemberModuleImport] = []
    var isModule = false
    var commonJSExport: String?
}

extension MemberImports {
    static func scriptModuleImports(in text: String) -> [MemberModuleImport] {
        scriptModuleStatements(in: text).map(\.0)
    }

    package static func scriptModuleStatements(in text: String) -> [(MemberModuleImport, isRequire: Bool)] {
        lines(of: text, containingAnyOf: ["import", "require"]).compactMap { line in
            let start = line.drop { $0 == " " || $0 == "\t" }
            let isImport = start.hasPrefix("import ") || start.hasPrefix("import{")
            let isRequire = (start.hasPrefix("const ") || start.hasPrefix("let ") || start.hasPrefix("var "))
                && start.contains("require(")
            // The statement runs on to its module's quoted name, past the lines and comments of a long import list.
            guard isImport || isRequire, let statement = scriptStatement(from: text[start.startIndex...]),
                  !statement.module.isEmpty,
                  !isRequire || statement.bindings.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("require(")
            else { return nil }
            return (
                scriptImport(of: statement.module, bindings: Substring(statement.bindings), isRequire: isRequire),
                isRequire
            )
        }
    }

    package static func scriptDefaultExport(in text: String) -> String? {
        for line in lines(of: text, containingAnyOf: ["export"]) {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.first == "export" else { continue }
            if words.dropFirst().first == "default" {
                let declaration = words.dropFirst(2).drop { $0 == "async" || $0 == "abstract" }
                let isDeclaration = ["function", "function*", "class", "interface"].contains(declaration.first ?? "")
                let name = if isDeclaration {
                    declaration.dropFirst().first?.prefix(while: isNameCharacter)
                } else {
                    declaration.count == 1 ? declaration.first?.prefix { $0 != ";" } : nil
                }
                if let name, MemberReferences.isIdentifier(String(name)) {
                    return String(name)
                }
            }
            if line.contains(" as default"), !line.contains(" from "),
               let open = line.firstIndex(of: "{"), let close = line.firstIndex(of: "}"), open < close
            {
                for item in line[line.index(after: open) ..< close].split(separator: ",") {
                    let parts = item.split(whereSeparator: \.isWhitespace)
                    if parts.count == 3, parts[1] == "as", parts[2] == "default" {
                        return String(parts[0])
                    }
                }
            }
        }
        return nil
    }

    /// Relative modules re-exported at file scope, together with the names they supply.
    package static func scriptReexports(
        in text: String, language: SourceLanguage, path: String
    ) -> [MemberModuleImport] {
        guard text.contains("export") else { return [] }
        return scriptModuleFacts(in: text, language: language, path: path, includeCommonJS: false)?.reexports ?? []
    }

    /// Discover complete statements even when the parser recovered from an unrelated syntax error.
    static func scriptModuleFacts(
        in text: String, language: SourceLanguage, path: String, includeCommonJS: Bool = true
    ) -> ScriptModuleFacts? {
        let hasCommonJS = includeCommonJS && text.contains("module.exports")
        var facts = ScriptModuleFacts()
        guard hasCommonJS || text.contains("export") || text.contains("import") else { return facts }
        guard let parser = scriptParser(language: language, path: path),
              let root = parser.parse(text)?.rootNode
        else { return nil }

        let cursor = root.treeCursor
        if cursor.goToFirstChild() {
            repeat {
                guard let node = cursor.currentNode, !node.isMissing else { continue }
                if node.nodeType == "import_statement" {
                    facts.isModule = true
                }
                let exported: (node: Node, text: String)? = switch node.nodeType {
                case "export_statement": (node, text)
                case "expression_statement": scriptSplitExport(of: node, in: text, parser: parser)
                default: nil
                }
                if let exported {
                    facts.isModule = true
                    if let reexport = scriptReexport(of: exported.node, in: exported.text) {
                        facts.reexports.append(reexport)
                    }
                }
            } while cursor.gotoNextSibling()
        }
        if hasCommonJS {
            facts.commonJSExport = scriptCommonJSExport(in: text, root: root)
        }
        return facts
    }

    private static func scriptParser(language: SourceLanguage, path: String) -> Parser? {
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

    /// The pinned grammars split a named export after a line break following the keyword.
    /// Reparse only a file-scope, standalone export keyword and a bounded named clause.
    private static func scriptSplitExport(
        of node: Node, in text: String, parser: Parser
    ) -> (node: Node, text: String)? {
        guard let keyword = node.namedChild(at: 0), keyword.nodeType == "identifier",
              let range = Range(keyword.range, in: text), text[range] == "export"
        else { return nil }
        let (clause, lineBreak) = scriptTrivia(in: text[range.upperBound...].prefix(scriptStatementLimit))
        guard lineBreak, clause.first == "{" else { return nil }
        let statement = "export " + clause
        guard let exported = parser.parse(statement)?.rootNode?.namedChild(at: 0),
              exported.nodeType == "export_statement", !exported.hasError
        else { return nil }
        return (exported, statement)
    }

    private static func scriptReexport(of node: Node, in text: String) -> MemberModuleImport? {
        // The pinned TypeScript grammar recovers export type * from as an export with a source and an error child.
        // Read the clause within that statement's range so a neighboring statement cannot supply the source.
        guard let source = node.child(byFieldName: "source"), source.nodeType == "string", !source.hasError,
              let range = Range(node.range, in: text)
        else { return nil }
        let tail = scriptTrivia(in: text[range].dropFirst("export".count)).rest
        guard tail.first == "{" || tail.first == "*" || tail.prefix(while: isNameCharacter) == "type",
              let statement = scriptStatement(from: tail)
        else { return nil }
        let header = statement.bindings[...]
        let typePrefix = header.prefix(while: isNameCharacter)
        let clause = (typePrefix == "type" ? header[typePrefix.endIndex...] : header).drop(while: \.isWhitespace)
        if clause.first == "{", let close = clause.firstIndex(of: "}"),
           clause[clause.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines) == "from"
        {
            return scriptImport(of: statement.module, bindings: Substring("import " + clause), isRequire: false)
        }
        guard clause.first == "*" else { return nil }
        let words = clause.dropFirst().split(whereSeparator: \.isWhitespace)
        if words == ["from"] {
            return MemberModuleImport(module: statement.module, importsAll: true)
        }
        guard words.count == 3, words[0] == "as", words[2] == "from",
              MemberReferences.isIdentifier(String(words[1]))
        else { return nil }
        return MemberModuleImport(module: statement.module, namespaces: [String(words[1])])
    }

    private static func scriptCommonJSExport(in text: String, root: Node) -> String? {
        let cursor = root.treeCursor
        var seenAssignment = false
        var exported: String?
        while let statement = cursor.currentNode {
            if let assignment = scriptExportsAssignment(in: statement, text: text) {
                guard !seenAssignment else { return nil }
                seenAssignment = true
                if let right = assignment.child(byFieldName: "right"), right.nodeType == "identifier",
                   let range = Range(right.range, in: text), MemberReferences.isIdentifier(String(text[range])),
                   scriptReferenceEnds(at: text[range.upperBound...])
                {
                    exported = String(text[range])
                }
            }
            // Template and JSX contents do not introduce module statements for this analysis.
            if !opaqueScriptNodes.contains(statement.nodeType ?? ""), cursor.goToFirstChild() {
                continue
            }
            while !cursor.gotoNextSibling() {
                guard cursor.gotoParent() else { return exported }
            }
        }
        return exported
    }

    private static let opaqueScriptNodes: Set<String> = [
        "ERROR", "ambient_declaration", "comment", "jsx_element", "jsx_self_closing_element", "regex", "string",
        "template_string"
    ]

    private static func scriptExportsAssignment(in statement: Node, text: String) -> Node? {
        guard statement.nodeType == "expression_statement",
              let assignment = statement.namedChild(at: 0), assignment.nodeType == "assignment_expression",
              let left = assignment.child(byFieldName: "left"), left.nodeType == "member_expression",
              let range = Range(left.range, in: text), text[range] == "module.exports"
        else { return nil }
        return assignment
    }

    private static func scriptTrivia(in text: Substring) -> (rest: Substring, lineBreak: Bool) {
        var rest = text
        var lineBreak = false
        while let first = rest.first {
            if first.isWhitespace {
                lineBreak = lineBreak || first.isNewline
                rest = rest.dropFirst()
            } else if first == "/", let end = commentEnd(in: rest) {
                lineBreak = lineBreak || rest[..<end].contains(where: \.isNewline)
                rest = rest[end...]
            } else {
                break
            }
        }
        return (rest, lineBreak)
    }

    private static func scriptReferenceEnds(at text: Substring) -> Bool {
        let (rest, lineBreak) = scriptTrivia(in: text)
        guard let next = rest.first, next != ";", next != "}" else { return true }
        guard lineBreak else { return false }
        // On a new line the expression may still continue, even across a comment.
        if rest.hasPrefix("++") || rest.hasPrefix("--") {
            return true
        }
        if next == "!", !rest.hasPrefix("!=") {
            return true
        }
        guard !"(.[]`?+-*/%<>=!&^|,:".contains(next) else { return false }
        let word = rest.prefix(while: isNameCharacter)
        return !["in", "instanceof", "as", "satisfies"].contains(word)
    }

    /// Repository-relative paths for a local script module, using the same stems as member visibility.
    package static func scriptCandidatePaths(for module: String, importedBy path: String) -> [String] {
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

    /// Ranges of explicit TypeScript global augmentations, which remain global in module files.
    static func scriptGlobalRanges(in text: String) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var remaining = text[...]
        var consumed = 0
        while let declaration = remaining.range(of: "declare global") {
            let suffix = remaining[declaration.upperBound...].drop(while: \.isWhitespace)
            guard suffix.first == "{", let end = endOfScriptBlock(in: suffix) else {
                let prefix = remaining[..<declaration.upperBound]
                consumed += prefix.utf16.count
                remaining = remaining[declaration.upperBound...]
                continue
            }
            let start = consumed + remaining[..<suffix.startIndex].utf16.count
            let length = suffix[..<end].utf16.count
            ranges.append(start ..< start + length)
            consumed = start + length
            remaining = remaining[end...]
        }
        return ranges
    }

    private static func endOfScriptBlock(in text: Substring) -> String.Index? {
        var cursor = text.startIndex
        var depth = 0
        while cursor < text.endIndex {
            let character = text[cursor]
            if character == "/", let after = commentEnd(in: text[cursor...]) {
                cursor = after
                continue
            }
            cursor = text.index(after: cursor)
            if character == "'" || character == "\"" || character == "`" {
                while cursor < text.endIndex {
                    let next = text[cursor]
                    cursor = text.index(after: cursor)
                    if next == character {
                        break
                    }
                    if next == "\\", cursor < text.endIndex {
                        cursor = text.index(after: cursor)
                    }
                }
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return cursor
                }
            }
        }
        return nil
    }

    /// The text of a script statement before its first string literal, with each `//` or `/* */` comment replaced by
    /// a space, and that literal's contents: the module of `import … from './card'` or `require('./card')`. Nil when
    /// no literal starts within the statement's first 4000 characters.
    private static let scriptStatementLimit = 4000

    private static func scriptStatement(from text: Substring) -> (bindings: String, module: String)? {
        var bindings = ""
        var index = text.startIndex
        let end = text.index(index, offsetBy: scriptStatementLimit, limitedBy: text.endIndex) ?? text.endIndex
        let slice = text[..<end]
        while index < end {
            let character = text[index]
            if character == ";" {
                return nil
            }
            if character == "'" || character == "\"" || character == "`" {
                let contents = slice[slice.index(after: index)...].prefix { $0 != character && !$0.isNewline }
                guard contents.endIndex < end, slice[contents.endIndex] == character else { return nil }
                return (bindings, String(contents))
            }
            if character == "/", let after = commentEnd(in: slice[index...]) {
                bindings.append(" ")
                index = after
            } else {
                bindings.append(character)
                index = text.index(after: index)
            }
        }
        return nil
    }

    /// Where the `//` or `/* */` comment that starts the text ends, or nil when none starts it.
    private static func commentEnd(in text: Substring) -> String.Index? {
        if text.hasPrefix("//") {
            return text.firstIndex(where: \.isNewline) ?? text.endIndex
        }
        if text.hasPrefix("/*") {
            return text.dropFirst(2).range(of: "*/")?.upperBound ?? text.endIndex
        }
        return nil
    }

    /// What `import a, { b, c as d }, * as e from` or `const { f, g: h } = require(` binds.
    private static func scriptImport(of module: String, bindings: Substring, isRequire: Bool) -> MemberModuleImport {
        var imported = MemberModuleImport(module: module)
        var clause = bindings.drop { $0 == " " || $0 == "\t" }
        if isRequire {
            clause = clause.drop { $0 != " " }.prefix { $0 != "=" }
        } else if let from = clause.range(of: "from", options: .backwards) {
            clause = clause.dropFirst("import".count)[..<from.lowerBound]
        } else {
            // `import './styles.css'` binds nothing.
            return imported
        }
        let separators: Set<Character> = [" ", "\t", "\n", "\r", ":"]
        let braced = clause.firstIndex(of: "{").map { clause[clause.index(after: $0)...].prefix { $0 != "}" } }
        for item in braced?.split(separator: ",") ?? [] {
            let words = item.split(whereSeparator: separators.contains).filter { $0 != "type" && $0 != "as" }
            guard let name = words.first.map(String.init), let local = words.last.map(String.init),
                  MemberReferences.isIdentifier(name), MemberReferences.isIdentifier(local)
            else { continue }
            imported.names[local] = name
        }
        for item in clause.prefix(while: { $0 != "{" }).split(separator: ",") {
            let words = item.split(whereSeparator: separators.contains).filter { $0 != "type" }
            let local = words.count == 3 && words[0] == "*" && words[1] == "as" ? words[2] : words.count == 1
                ? words[0]
                : nil
            if let local, MemberReferences.isIdentifier(String(local)) {
                if words.count == 3 || isRequire {
                    imported.namespaces.insert(String(local))
                } else {
                    imported.names[String(local)] = "default"
                }
            }
        }
        return imported
    }
}
