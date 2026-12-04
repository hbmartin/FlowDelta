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
        let assignments = lines(of: text, containingAnyOf: ["module.exports"]).flatMap(statementStarts)
            .compactMap { line -> Substring? in
                guard line.hasPrefix("module.exports") else { return nil }
                let tail = line.dropFirst("module.exports".count).drop(while: \.isWhitespace)
                guard tail.first == "=" else { return nil }
                return tail.dropFirst().drop(while: \.isWhitespace)
            }
        guard assignments.count == 1, let value = assignments.first else { return nil }
        let name = value.prefix(while: isNameCharacter)
        let rest = value.dropFirst(name.count).drop(while: \.isWhitespace)
        guard MemberReferences.isIdentifier(String(name)),
              rest.isEmpty || rest.hasPrefix(";") || rest.hasPrefix("//") || rest.hasPrefix("/*")
        else { return nil }
        return String(name)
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
        lines(of: text, containingAnyOf: ["export"]).flatMap(statementStarts).compactMap { start in
            guard start.hasPrefix("export "),
                  let statement = scriptStatement(from: text[start.startIndex...])
            else { return nil }
            let header = statement.bindings.dropFirst("export".count).trimmingCharacters(in: .whitespacesAndNewlines)
            let clause = header.hasPrefix("type ") ? header.dropFirst("type ".count)[...] : header[...]
            if clause.first == "{", let close = clause.firstIndex(of: "}"),
               clause[clause.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines) == "from"
            {
                return scriptImport(of: statement.module, bindings: Substring("import " + clause), isRequire: false)
            }
            let words = clause.split(whereSeparator: \.isWhitespace)
            if words == ["*", "from"] {
                return MemberModuleImport(module: statement.module, importsAll: true)
            }
            guard words.count == 4, words[0] == "*", words[1] == "as", words[3] == "from" else { return nil }
            return scriptImport(of: statement.module, bindings: Substring("import " + clause), isRequire: false)
        }
    }

    private static func statementStarts(_ line: Substring) -> [Substring] {
        var starts = [line.drop(while: \.isWhitespace)]
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            index = line.index(after: index)
            switch character {
            case ";":
                starts.append(line[index...].drop(while: \.isWhitespace))
            case "'", "\"", "`":
                while index < line.endIndex {
                    let next = line[index]
                    index = line.index(after: index)
                    if next == character {
                        break
                    }
                    if next == "\\", index < line.endIndex {
                        index = line.index(after: index)
                    }
                }
            case "/":
                if let after = commentEnd(in: line[line.index(before: index)...]) {
                    index = after
                }
            default:
                break
            }
        }
        return starts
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
