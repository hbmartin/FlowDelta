import Foundation

/// The module and package names a file imports, read from its text, and each language's well-known globals.
///
/// Swift and script imports and Swift type aliases are read only from the lines that name their keyword, which a
/// text search finds, since most of a file's lines import nothing.
enum MemberImports {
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
                let words = trimmed.split(separator: " ")
                if let index = words.firstIndex(of: "import"), index + 1 < words.count {
                    names.formUnion(words[words.count - 1].split(separator: ".").prefix(1).map(String.init))
                }
            }
        }
        return names
    }

    /// The Swift type aliases a file declares, such as `typealias Review = GraphAccessibilityReview`, as each alias's
    /// name and its target's last name component.
    static func aliases(in text: String) -> [(name: String, target: String)] {
        lines(of: text, containingAnyOf: ["typealias"]).compactMap { line in
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let index = words.firstIndex(of: "typealias"), index + 3 < words.count, words[index + 2] == "="
            else { return nil }
            let target = words[index + 3].prefix { $0 != "<" && $0 != "?" && $0 != "!" }
            guard let type = target.split(separator: ".").last, MemberReferences.isIdentifier(String(type)),
                  MemberReferences.isIdentifier(String(words[index + 1]))
            else { return nil }
            return (String(words[index + 1]), String(type))
        }
    }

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

private extension Substring {
    var trimmingQuotes: Substring {
        drop { $0 == "\"" }.prefix { $0 != "\"" }
    }
}
