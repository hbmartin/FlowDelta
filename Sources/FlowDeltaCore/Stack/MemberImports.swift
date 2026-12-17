import Foundation

/// The module and package names a file imports, and each language's well-known globals.
///
/// Swift imports are read from the lines that name their keyword.
package enum MemberImports {
    static func names(in text: String, language: SourceLanguage) -> Set<String> {
        let family = MemberFamily(language)
        let lines: [Substring] = switch family {
        case .swift: lines(of: text, containingAnyOf: ["import"])
        // Rust reaches modules through `::`, never through a `.` receiver.
        case .script, .rust: []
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
            case .script, .rust:
                break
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

    // MARK: Modules

    /// The import statements of a TypeScript, JavaScript or Python file, in source order; none in Swift or Go. A
    /// script's `import … from '…'` or `import '…'`, across the lines of its list, and `const … = require('…')`;
    /// Python's `import a.b as c, d` and `from m import a, b as c`, across the lines of a parenthesized list. Python's
    /// `from m import a` also imports the submodule `m.a`, if there is one, as the namespace `a`.
    package static func moduleImports(in text: String, language: SourceLanguage) -> [MemberModuleImport] {
        switch MemberFamily(language) {
        case .script:
            scriptModuleFacts(in: text, language: language, path: "")?.imports.map(\.0) ?? []
        case .python: pythonModuleImports(in: text)
        case .swift, .go, .rust: []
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

    static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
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
    /// Paths compare by their bytes, as git compares them, so a module never names the file at the other spelling of
    /// its path, such as `cafe\u{301}/box.py` for `caf\u{e9}/box.py`. A Python module's names first take the form
    /// Python reads them in, as `pythonModule(_:)` gives it.
    static func module(_ module: String, importedBy importer: String, is path: String, family: MemberFamily) -> Bool {
        switch family {
        case .script:
            let file = scriptStem(of: path)
            if let targets = scriptModuleStems(for: module, importedBy: importer) {
                return targets.contains { ExactPath.isSame($0, as: file) }
            }
            let stems = [file] + (file.hasSuffix("/index") ? [String(file.dropLast("/index".count))] : [])
            guard let name = scriptModuleSuffix(for: module) else { return false }
            return stems.contains { endsInComponents($0, name) }
        case .python:
            let module = pythonModule(module)
            let file = Self.stem(of: path, extensions: [".py"])
            let stems = [file] + (file.hasSuffix("/__init__") ? [String(file.dropLast("/__init__".count))] : [])
            let dots = module.prefix { $0 == "." }.count
            let name = module.dropFirst(dots).replacingOccurrences(of: ".", with: "/")
            if dots == 0, name == "__init__" {
                // A script run from its package directory has that directory first on its module path.
                let local = directory(of: importer)
                return file == name || !local.isEmpty && ExactPath.isSame(file, as: local + "/__init__")
            }
            guard dots > 0 else { return stems.contains { endsInComponents($0, name) } }
            // One dot is the importer's own package.
            var parent = directory(of: importer)
            for _ in 1 ..< dots {
                parent = directory(of: parent)
            }
            let named = normalized(parent + "/" + name)
            return stems.contains { ExactPath.isSame($0, as: named) }
        case .swift, .go, .rust:
            return false
        }
    }

    /// A Python module as the import system looks it up: each of its dotted names in NFKC, the form Python reads every
    /// identifier in, so that `cafe\u{301}` names the module `caf\u{e9}` and `\u{FB01}le` names `file`. Its dots,
    /// leading ones included, stay as they are. The paths it is then compared with keep their bytes.
    static func pythonModule(_ module: String) -> String {
        guard !module.utf8.allSatisfy({ $0 < 0x80 }) else { return module }
        return module.split(separator: ".", omittingEmptySubsequences: false)
            .map { String($0).precomposedStringWithCompatibilityMapping }
            .joined(separator: ".")
    }

    /// Whether the stem is the components of `name` or ends in them after a `/`, byte for byte.
    private static func endsInComponents(_ stem: String, _ name: String) -> Bool {
        let suffix = "/" + name
        return ExactPath.isSame(stem, as: name) || stem.utf8.reversed().starts(with: suffix.utf8.reversed())
    }

    static let scriptExtensions = [".d.ts", ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"]

    /// The path without the first of the extensions it ends with.
    static func stem(of path: String, extensions: [String]) -> String {
        extensions.first(where: path.hasSuffix).map { String(path.dropLast($0.count)) } ?? path
    }

    /// The directory of a path, or the empty string at the top level.
    static func directory(of path: String) -> String {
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
        case .rust: rustGlobals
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

    /// A Go package clause follows only whitespace, a possible BOM, and comments such as build constraints.
    static func goPackageName(in text: String) -> String? {
        var source = text[...]
        if source.first == "\u{FEFF}" {
            source.removeFirst()
        }
        guard let declaration = skippingGoTrivia(source), declaration.hasPrefix("package") else { return nil }
        let clause = declaration.dropFirst("package".count)
        guard let name = skippingGoTrivia(clause), name.startIndex != clause.startIndex else { return nil }
        let identifier = String(name.prefix(while: isNameCharacter))
        return MemberReferences.isIdentifier(identifier) ? identifier : nil
    }

    private static func skippingGoTrivia(_ text: Substring) -> Substring? {
        var source = text
        while true {
            source = source.drop(while: \.isWhitespace)
            if source.hasPrefix("//") {
                source = source.drop(while: { !$0.isNewline })
            } else if source.hasPrefix("/*") {
                guard let end = source.dropFirst(2).range(of: "*/")?.upperBound else { return nil }
                source = source[end...]
            } else {
                return source
            }
        }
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

    /// The standard crates, which a Rust path such as `std::mem::swap` reaches without a `use`.
    private static let rustGlobals: Set<String> = ["alloc", "core", "std"]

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
