import Foundation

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

    package static func scriptCommonJSExport(in text: String) -> String? {
        let exports = "module.exports"
        let assignments = scriptStatementStarts(in: text, matching: exports).compactMap { start -> Substring? in
            let tail = scriptTrivia(in: start.dropFirst(exports.count)).rest
            guard tail.first == "=", !tail.hasPrefix("=="), !tail.hasPrefix("=>") else { return nil }
            return scriptTrivia(in: tail.dropFirst()).rest
        }
        guard assignments.count == 1, let value = assignments.first else { return nil }
        let name = value.prefix(while: isNameCharacter)
        let identifier = String(name)
        guard MemberReferences.isIdentifier(identifier),
              scriptReferenceEnds(at: value[name.endIndex...])
        else { return nil }
        return identifier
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

    /// Relative modules re-exported by a script file, together with the names they supply.
    package static func scriptReexports(in text: String) -> [MemberModuleImport] {
        scriptStatementStarts(in: text, matching: "export").compactMap { start in
            let afterKeyword = start.dropFirst("export".count)
            guard let next = afterKeyword.first, !isNameCharacter(next) else { return nil }
            let tail = scriptTrivia(in: afterKeyword).rest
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
    }

    /// Find potential statement starts without treating delimiters inside comments or literals as code.
    private static func scriptStatementStarts(in text: String, matching prefix: String) -> [Substring] {
        guard text.contains(prefix) else { return [] }
        var starts: [Substring] = []
        var index = text.startIndex
        var atStart = true
        var context = ScriptTokenContext()
        while index < text.endIndex {
            let (rest, lineBreak) = scriptTrivia(in: text[index...])
            guard let character = rest.first else { break }
            atStart = atStart || lineBreak
            if atStart, rest.hasPrefix(prefix) {
                starts.append(rest)
            }
            if character == "`" {
                index = scriptTemplateEnd(in: rest)
                context.consumeLiteral()
            } else {
                index = context.advance(in: rest, startingWith: character, afterLineBreak: lineBreak)
            }
            atStart = character == ";"
        }
        return starts
    }

    private enum ScriptParenthesis {
        case group, control, function(declaration: Bool)
    }

    /// Newlines can begin a statement without changing whether a following slash can start an operand.
    private struct ScriptTokenContext {
        private var allowsRegex = true
        private var afterDot = false
        private var controlHead = false
        private var functionHead: Bool?
        private var nextBrace: Bool?
        private var parentheses: [ScriptParenthesis] = []
        private var braces: [Bool] = []
        private var statementStart: Bool

        init(statementStart: Bool = true) {
            self.statementStart = statementStart
        }

        var isInsideBraces: Bool {
            !braces.isEmpty
        }

        mutating func consumeLiteral() {
            allowsRegex = false
            afterDot = false
            controlHead = false
            functionHead = nil
            nextBrace = nil
            statementStart = false
        }

        mutating func advance(
            in text: Substring, startingWith character: Character, afterLineBreak: Bool
        ) -> String.Index {
            if character == "'" || character == "\"" || character == "/" && allowsRegex,
               let end = scriptDelimitedEnd(in: text, delimiter: character)
            {
                consumeLiteral()
                return end
            }
            let word = text.prefix(while: MemberImports.isNameCharacter)
            if !word.isEmpty {
                consumeWord(word, in: text, afterLineBreak: afterLineBreak)
                return word.endIndex
            }
            return consumePunctuation(character, in: text)
        }

        private mutating func consumeWord(_ word: Substring, in text: Substring, afterLineBreak: Bool) {
            if word == "function", !afterDot,
               let next = scriptTrivia(in: text[word.endIndex...]).rest.first,
               next == "(" || next == "*" || MemberImports.isNameCharacter(next)
            {
                functionHead = statementStart || afterLineBreak && !allowsRegex
            }
            allowsRegex = !afterDot && Self.expressionKeywords.contains(word)
            controlHead = !afterDot && Self.controlKeywords.contains(word)
            nextBrace = Self.blockKeywords.contains(word) && !afterDot ? true : nil
            statementStart = statementStart && Self.declarationPrefixes.contains(word)
            afterDot = false
        }

        private mutating func consumePunctuation(_ character: Character, in text: Substring) -> String.Index {
            let brace = nextBrace
            let startsStatement = statementStart
            nextBrace = nil
            statementStart = false
            defer {
                afterDot = character == "."
                controlHead = false
                if character != "*" {
                    functionHead = nil
                }
            }
            if text.hasPrefix("++") || text.hasPrefix("--") {
                return text.index(text.startIndex, offsetBy: 2)
            }
            switch character {
            case "(":
                let paren = functionHead.map { ScriptParenthesis.function(declaration: $0) }
                    ?? (controlHead ? .control : .group)
                parentheses.append(paren)
                allowsRegex = true
            case ")":
                switch parentheses.popLast() {
                case .control:
                    nextBrace = true
                    allowsRegex = true
                case let .function(declaration):
                    nextBrace = declaration
                    allowsRegex = false
                case .group, nil:
                    allowsRegex = false
                }
            case "{":
                braces.append(brace ?? startsStatement)
                statementStart = brace != nil || startsStatement
                allowsRegex = true
            case "}":
                statementStart = braces.popLast() == true
                allowsRegex = statementStart
            case ";":
                statementStart = true
                allowsRegex = true
            case "<":
                // A contiguous closing tag does not start a regex in JSX or TSX.
                allowsRegex = !text.hasPrefix("</")
            default:
                allowsRegex = "[,:?=+-*/%&|^!~>".contains(character)
            }
            return text.index(after: text.startIndex)
        }

        private static let expressionKeywords: Set<Substring> = [
            "await", "case", "delete", "do", "else", "in", "instanceof", "return", "throw", "typeof", "void", "yield"
        ]
        private static let controlKeywords: Set<Substring> = ["catch", "for", "if", "switch", "while", "with"]
        private static let blockKeywords: Set<Substring> = ["do", "else", "finally", "try"]
        private static let declarationPrefixes: Set<Substring> = ["async", "default", "export"]
    }

    private static func scriptDelimitedEnd(in text: Substring, delimiter: Character) -> String.Index? {
        let regex = delimiter == "/"
        var index = text.index(after: text.startIndex)
        var inClass = false
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if character == delimiter, !inClass {
                return regex ? text[index...].prefix(while: isNameCharacter).endIndex : index
            }
            if character == "\\", index < text.endIndex {
                if regex, text[index].isNewline {
                    return nil
                }
                index = text.index(after: index)
            } else if regex, character == "[" || character == "]" {
                inClass = character == "["
            } else if character.isNewline {
                return regex ? nil : text.index(before: index)
            }
        }
        return regex ? nil : text.endIndex
    }

    /// Skip template text and its substitutions without exposing their tokens as module statements.
    private static func scriptTemplateEnd(in text: Substring) -> String.Index {
        // Nil denotes template text. An interpolation uses the same token and brace context as ordinary code.
        var frames: [ScriptTokenContext?] = [nil]
        var index = text.index(after: text.startIndex)
        while let depth = frames.indices.last, index < text.endIndex {
            if frames[depth] == nil {
                let character = text[index]
                index = text.index(after: index)
                if character == "`" {
                    frames.removeLast()
                } else if character == "$", index < text.endIndex, text[index] == "{" {
                    index = text.index(after: index)
                    frames.append(ScriptTokenContext(statementStart: false))
                } else if character == "\\", index < text.endIndex {
                    index = text.index(after: index)
                }
                continue
            }
            let (rest, lineBreak) = scriptTrivia(in: text[index...])
            guard let character = rest.first else { return text.endIndex }
            switch character {
            case "}" where frames[depth]?.isInsideBraces != true:
                frames.removeLast()
                index = text.index(after: rest.startIndex)
            case "`":
                frames[depth]?.consumeLiteral()
                frames.append(nil)
                index = text.index(after: rest.startIndex)
            default:
                index = frames[depth]?.advance(in: rest, startingWith: character, afterLineBreak: lineBreak)
                    ?? text.index(after: rest.startIndex)
            }
        }
        return index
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

    static func isScriptModule(_ text: String) -> Bool {
        lines(of: text, containingAnyOf: ["import", "export"]).contains { line in
            let code = line.drop(while: \.isWhitespace)
            return code.hasPrefix("import ") || code.hasPrefix("import{") || code.hasPrefix("export ")
                || code.hasPrefix("export{")
        }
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
    private static func scriptStatement(from text: Substring) -> (bindings: String, module: String)? {
        var bindings = ""
        var index = text.startIndex
        let end = text.index(index, offsetBy: 4000, limitedBy: text.endIndex) ?? text.endIndex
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
