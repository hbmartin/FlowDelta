import Foundation

/// The module and package names a file imports, read from its text, and each language's well-known globals.
///
/// Swift and script imports and Swift type aliases are read only from the lines that name their keyword, which a
/// text search finds, since most of a file's lines import nothing.
package enum MemberImports {
    static func names(in text: String, language: SourceLanguage) -> Set<String> {
        let family = MemberFamily(language)
        let lines: [Substring] = switch family {
        case .swift: lines(of: text, containingAnyOf: ["import"])
        case .script: lines(of: text, containingAnyOf: ["import", "require"])
        // An import list continues on lines without the keyword.
        case .go, .python: text.range(of: "import", options: .literal) == nil
            ? []
            : text.split(whereSeparator: \.isNewline)
        }
        var names: Set<String> = []
        var inBlock = false
        for line in lines {
            let trimmed = String(line.drop { $0 == " " || $0 == "\t" })
            switch family {
            case .go:
                names.formUnion(goImports(trimmed, inBlock: &inBlock))
            case .python:
                names.formUnion(pythonImports(trimmed, inBlock: &inBlock))
            case .script:
                names.formUnion(scriptImports(trimmed))
            case .swift:
                let source = trimmed[..<(trimmed.range(of: "//")?.lowerBound ?? trimmed.endIndex)]
                let words = source.split(whereSeparator: \.isWhitespace)
                if let index = words.firstIndex(of: "import"), index + 1 < words.count {
                    let clause = words[(index + 1)...]
                    let module = swiftImportKinds.contains(clause.first ?? "") ? clause.dropFirst().first : clause.first
                    if let name = module?.prefix(while: { $0 != "." && $0 != ";" && $0 != "/" }), !name.isEmpty {
                        names.insert(String(name))
                    }
                }
            }
        }
        return names
    }

    private static let swiftImportKinds: Set<Substring> = [
        "typealias", "struct", "class", "enum", "protocol", "let", "var", "func"
    ]

    /// The Swift type aliases a file declares, such as `typealias Review = GraphAccessibilityReview`, as each alias's
    /// name and its target's last name component.
    static func aliases(in text: String) -> [(name: String, target: String)] {
        lines(of: text, containingAnyOf: ["typealias"]).compactMap { line in
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let index = words.firstIndex(of: "typealias"), index + 3 < words.count, words[index + 2] == "="
            else { return nil }
            let target = words[index + 3].prefix { $0 != "<" && $0 != "?" && $0 != "!" }
            let parts = target.split(separator: ".")
            guard !parts.isEmpty, parts.allSatisfy({ MemberReferences.isIdentifier(String($0)) }),
                  MemberReferences.isIdentifier(String(words[index + 1]))
            else { return nil }
            return (String(words[index + 1]), String(target))
        }
    }

    // MARK: Modules

    /// The import statements of a TypeScript, JavaScript or Python file, in source order; none in Swift or Go. A
    /// script's `import … from '…'` or `import '…'`, across the lines of its list, and `const … = require('…')`;
    /// Python's `import a.b as c, d` and `from m import a, b as c`, across the lines of a parenthesized list. Python's
    /// `from m import a` also imports the submodule `m.a`, if there is one, as the namespace `a`.
    package static func moduleImports(in text: String, language: SourceLanguage) -> [MemberModuleImport] {
        switch MemberFamily(language) {
        case .script: scriptModuleImports(in: text)
        case .python: pythonModuleImports(in: text)
        case .swift, .go: []
        }
    }

    /// The names that the text qualifies with each of the namespaces, such as `Props` in `Util.Props`: the identifier
    /// after each `namespace.` that does not continue another name.
    static func qualifiedNames(in text: String, by namespaces: Set<String>) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for namespace in namespaces {
            var rest = text.startIndex ..< text.endIndex
            while let found = text.range(of: namespace + ".", options: .literal, range: rest) {
                rest = found.upperBound ..< text.endIndex
                if let before = text[..<found.lowerBound].last, before == "." || isNameCharacter(before) {
                    continue
                }
                let name = text[found.upperBound...].prefix(while: isNameCharacter)
                if !name.isEmpty {
                    result[namespace, default: []].insert(String(name))
                }
            }
        }
        return result
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }

    private static func scriptModuleImports(in text: String) -> [MemberModuleImport] {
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
            return scriptImport(of: statement.module, bindings: Substring(statement.bindings), isRequire: isRequire)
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

    /// Relative modules re-exported by a script file, together with the names they supply.
    package static func scriptReexports(in text: String) -> [MemberModuleImport] {
        lines(of: text, containingAnyOf: ["export"]).compactMap { line in
            let start = line.drop { $0 == " " || $0 == "\t" }
            guard start.hasPrefix("export "),
                  let statement = scriptStatement(from: text[start.startIndex...])
            else { return nil }
            let header = statement.bindings.dropFirst("export".count).trimmingCharacters(in: .whitespacesAndNewlines)
            let clause = header.hasPrefix("type ") ? header.dropFirst("type ".count)[...] : header[...]
            guard clause.hasSuffix("from"), clause.hasPrefix("{") || clause.hasPrefix("*") else { return nil }
            if clause.dropLast(4).trimmingCharacters(in: .whitespacesAndNewlines) == "*" {
                return MemberModuleImport(module: statement.module, importsAll: true)
            }
            return scriptImport(of: statement.module, bindings: Substring("import " + clause), isRequire: false)
        }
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

    private static func pythonModuleImports(in text: String) -> [MemberModuleImport] {
        lines(of: text, containingAnyOf: ["import"]).flatMap { line -> [MemberModuleImport] in
            let statement = line.drop { $0 == " " || $0 == "\t" }.prefix { $0 != "#" }
            if statement.hasPrefix("import ") {
                return statement.dropFirst("import ".count).split(separator: ",").compactMap { clause in
                    let words = clause.split(whereSeparator: { " \t\\".contains($0) })
                    guard let module = words.first else { return nil }
                    let local = words.count == 3 && words[1] == "as" ? words[2] : module
                    return MemberModuleImport(module: String(module), namespaces: [String(local)])
                }
            }
            guard statement.hasPrefix("from "), let keyword = statement.range(of: " import ") else { return [] }
            let module = statement[..<keyword.lowerBound].dropFirst("from".count).trimmingCharacters(in: .whitespaces)
            var list = String(statement[keyword.upperBound...])
            if list.drop(while: { $0 == " " }).hasPrefix("("), !list.contains(")") {
                // A parenthesized list runs on to its `)`, past the comments on its lines and any `)` in them.
                for next in text[line.endIndex...].prefix(4000).split(whereSeparator: \.isNewline) {
                    let code = next.prefix { $0 != "#" }
                    list += " " + code.prefix { $0 != ")" }
                    if code.contains(")") {
                        break
                    }
                }
            }
            return pythonImport(of: module, list: list)
        }
    }

    /// What `from module import a, b as c` or `from module import *` binds: the names, and each one's submodule.
    private static func pythonImport(of module: String, list: String) -> [MemberModuleImport] {
        var imported = MemberModuleImport(module: module)
        var submodules: [MemberModuleImport] = []
        for item in list.split(separator: ",") {
            let words = item.split(whereSeparator: { " \t()\\".contains($0) })
            if words == ["*"] {
                imported.importsAll = true
            }
            guard let name = words.first.map(String.init), MemberReferences.isIdentifier(name) else { continue }
            let local = words.count == 3 && words[1] == "as" ? String(words[2]) : name
            imported.names[local] = name
            let parent = module.allSatisfy { $0 == "." } ? module : module + "."
            submodules.append(MemberModuleImport(module: parent + name, namespaces: [local]))
        }
        return [imported] + submodules
    }

    /// Whether the module that a file at `importer` imports as `module` is the file at `path`. A script's relative
    /// module resolves from the importer's directory, with or without its extension or an `index` file; a Python
    /// module's leading dots climb from the importer's package. Any other script module, such as `@/components/card`,
    /// names a file by its trailing path components, when it has two or more, and a Python module by its dotted ones.
    static func module(_ module: String, importedBy importer: String, is path: String, family: MemberFamily) -> Bool {
        switch family {
        case .script:
            let file = Self.stem(of: path, extensions: scriptExtensions)
            let stems = [file] + (file.hasSuffix("/index") ? [String(file.dropLast("/index".count))] : [])
            var name = Self.stem(of: module, extensions: scriptExtensions)
            if name.hasPrefix(".") {
                return stems.contains(normalized(directory(of: importer) + "/" + name))
            }
            for alias in ["@/", "~/"] where name.hasPrefix(alias) {
                name.removeFirst(alias.count)
            }
            return name.contains("/") && stems.contains { $0 == name || $0.hasSuffix("/" + name) }
        case .python:
            let file = Self.stem(of: path, extensions: [".py"])
            let stems = [file] + (file.hasSuffix("/__init__") ? [String(file.dropLast("/__init__".count))] : [])
            let dots = module.prefix { $0 == "." }.count
            let name = module.dropFirst(dots).replacingOccurrences(of: ".", with: "/")
            guard dots > 0 else { return stems.contains { $0 == name || $0.hasSuffix("/" + name) } }
            // One dot is the importer's own package.
            var parent = directory(of: importer)
            for _ in 1 ..< dots {
                parent = directory(of: parent)
            }
            return stems.contains(normalized(parent + "/" + name))
        case .swift, .go:
            return false
        }
    }

    private static let scriptExtensions = [".d.ts", ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"]

    /// The path without the first of the extensions it ends with.
    private static func stem(of path: String, extensions: [String]) -> String {
        extensions.first(where: path.hasSuffix).map { String(path.dropLast($0.count)) } ?? path
    }

    /// The directory of a path, or the empty string at the top level.
    private static func directory(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    /// The path without its `.` components, and without each `..` and the component before it.
    private static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == "..", !parts.isEmpty, parts.last != ".." {
                parts.removeLast()
            } else {
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    // MARK: Globals

    static func globals(of family: MemberFamily) -> Set<String> {
        switch family {
        case .script: scriptGlobals
        case .python: pythonGlobals
        case .go: goGlobals
        case .swift: []
        }
    }

    /// The lines of `text.split(whereSeparator: \.isNewline)` that contain one of the words, in source order, found by
    /// a text search rather than by reading every line.
    static func lines(of text: String, containingAnyOf words: [String]) -> [Substring] {
        var lines: [Substring] = []
        var starts: Set<String.Index> = []
        for word in words {
            var rest = text.startIndex ..< text.endIndex
            while let found = text.range(of: word, options: .literal, range: rest) {
                let start = text[..<found.lowerBound].lastIndex(where: \.isNewline).map(text.index(after:))
                    ?? text.startIndex
                let end = text[found.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
                if starts.insert(start).inserted {
                    lines.append(text[start ..< end])
                }
                rest = end ..< text.endIndex
            }
        }
        return words.count > 1 ? lines.sorted { $0.startIndex < $1.startIndex } : lines
    }

    // MARK: Languages

    private static let scriptGlobals: Set<String> = [
        "Array", "Boolean", "Buffer", "Date", "Error", "Intl", "JSON", "Map", "Math", "Number", "Object", "Promise",
        "Reflect", "Set", "String", "Symbol", "console", "document", "exports", "globalThis", "localStorage",
        "location", "module", "navigator", "process", "require", "sessionStorage", "window"
    ]

    private static let pythonGlobals: Set<String> = [
        "argparse", "asyncio", "collections", "copy", "dataclasses", "datetime", "enum", "functools", "inspect",
        "io", "itertools", "json", "logging", "math", "os", "pathlib", "random", "re", "shutil", "string",
        "struct", "subprocess", "sys", "threading", "time", "typing", "unittest"
    ]

    private static let goGlobals: Set<String> = [
        "atomic", "bufio", "bytes", "context", "errors", "exec", "filepath", "fmt", "http", "io", "ioutil", "json",
        "log", "maps", "math", "os", "path", "rand", "reflect", "regexp", "slices", "sort", "strconv", "strings",
        "sync", "template", "time", "unicode", "url", "utf8"
    ]

    /// `import "fmt"`, `import al "path/x"` and the specs of an `import ( … )` block.
    private static func goImports(_ line: String, inBlock: inout Bool) -> [String] {
        var spec = Substring(line)
        if inBlock {
            if line.hasPrefix(")") {
                inBlock = false
                return []
            }
        } else if line.hasPrefix("import ") {
            spec = spec.dropFirst("import ".count).drop { $0 == " " }
            if spec.hasPrefix("(") {
                inBlock = true
                spec = spec.dropFirst()
            }
        } else {
            return []
        }
        let words = spec.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let path = words.first(where: { $0.hasPrefix("\"") }) else { return [] }
        if let alias = words.first, alias != path {
            return alias == "_" || alias == "." ? [] : [String(alias)]
        }
        let parts = path.trimmingQuotes.split(separator: "/")
        guard let last = parts.last else { return [] }
        let isVersion = last.first == "v" && last.dropFirst().allSatisfy(\.isNumber) && last.count > 1
        return [String(isVersion && parts.count > 1 ? parts[parts.count - 2] : last)]
    }

    /// `import a.b as c, d`, and the names of `from x import y` across a parenthesized list.
    private static func pythonImports(_ line: String, inBlock: inout Bool) -> [String] {
        var list: Substring
        if inBlock {
            list = Substring(line)
        } else if line.hasPrefix("import ") {
            list = line.dropFirst("import ".count)
            return list.split(separator: ",").compactMap { importedName($0, dotted: true) }
        } else if line.hasPrefix("from "),
                  let clause = line.split(separator: " import ", maxSplits: 1).dropFirst().first
        {
            list = clause.drop { $0 == " " }
            inBlock = list.hasPrefix("(")
        } else {
            return []
        }
        if list.contains(")") {
            inBlock = false
        }
        return list.split(separator: ",").compactMap { importedName($0, dotted: false) }
    }

    /// `import * as Y`, `import X, { a, b as c }`, and `const X = require(…)`.
    private static func scriptImports(_ line: String) -> [String] {
        let isImport = line.hasPrefix("import ") && line.contains(" from ")
        let isRequire = (line.hasPrefix("const ") || line.hasPrefix("let ") || line.hasPrefix("var "))
            && line.contains("require(")
        guard isImport || isRequire else { return [] }
        let head = line.split(separator: isImport ? " from " : "=", maxSplits: 1).first ?? ""
        let words = head.dropFirst(isImport ? "import ".count : 0)
            .split(whereSeparator: { $0 == "," || $0 == "{" || $0 == "}" })
        return words.compactMap { word in
            let parts = word.split(separator: " ")
            guard let last = parts.last, !["const", "let", "var", "type"].contains(String(last)) else { return nil }
            return MemberReferences.isIdentifier(String(last)) ? String(last) : nil
        }
    }

    /// The name an import clause binds: its alias, or its first (or only) dotted component.
    private static func importedName(_ clause: Substring, dotted: Bool) -> String? {
        let words = clause.split(whereSeparator: { " \t()\\".contains($0) })
        guard let first = words.first else { return nil }
        let name = words.count >= 3 && words[words.count - 2] == "as"
            ? String(words[words.count - 1])
            : String(dotted ? first.split(separator: ".").first ?? first : first)
        return MemberReferences.isIdentifier(name) ? name : nil
    }
}

/// One import statement of a TypeScript, JavaScript or Python file: the module it names, and the names the file then
/// gives what the module declares.
package struct MemberModuleImport: Codable, Hashable, Sendable {
    /// The module as written, such as `./card` or `app.card`.
    package let module: String
    /// The names it imports from the module, by the name each has in the file: `P` for `Props` in
    /// `{ Props as P }`.
    package var names: [String: String] = [:]
    /// Whether it imports every name of the module, as Python's `from m import *` does.
    var importsAll = false
    /// The names it gives the whole module, which the file qualifies the module's names with: a namespace or default
    /// import, the variable a whole `require` initializes, or Python's `import a.b` (`a.b`) or `import a.b as c`
    /// (`c`).
    package var namespaces: Set<String> = []

    /// Whether the file names the module's type `exported` as `local`, or by any name when `local` is nil, through
    /// this import: by importing it, by a default import of the type's own name (`import Card from './Card'`), or by
    /// qualifying it with one of the import's namespaces (`qualified`, the names the file qualifies with each
    /// namespace).
    func isNaming(_ exported: String, as local: String?, qualified: [String: Set<String>]) -> Bool {
        let isSameName = local == nil || local == exported
        if isSameName, importsAll || namespaces.contains(exported) {
            return true
        }
        if let local, names[local] == exported {
            return true
        }
        if local == nil, names.values.contains(exported) {
            return true
        }
        return isSameName && namespaces.contains { qualified[$0]?.contains(exported) == true }
    }
}

private extension Substring {
    var trimmingQuotes: Substring {
        drop { $0 == "\"" }.prefix { $0 != "\"" }
    }
}
