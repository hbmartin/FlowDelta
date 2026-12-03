import FlowDeltaCore
import Foundation

/// What a file's imports say about the callees of its calls, read from its text.
struct CallImports: Sendable {
    /// Where a name that a TypeScript or JavaScript file imports comes from.
    struct Origin: Hashable, Sendable {
        /// The name the module exports it by.
        let name: String
        /// The module's specifier, such as `./util` or `lodash`.
        let specifier: String
    }

    /// Each name a TypeScript or JavaScript file imports with `import` or `require`, by the name it has in the file.
    private(set) var origins: [String: Origin] = [:]
    /// Each alias a Python or Go file gives a module or package, such as `h` in `import helpers as h`, with the
    /// module's or package's name: its last component.
    private(set) var aliases: [String: String] = [:]

    init() {}

    init(text: String, language: SourceLanguage) {
        switch MemberFamily(language) {
        case .script: readScript(text)
        case .python: readPython(text)
        case .go: readGo(text)
        case .swift: break
        }
    }

    // MARK: TypeScript and JavaScript

    /// `import a, { b, c as d } from './x'` and `const { e, f: g } = require('./y')`, across lines.
    private mutating func readScript(_ text: String) {
        var statement: String?
        var lines = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if statement == nil, Self.startsImport(trimmed) {
                statement = ""
                lines = 0
            }
            guard let current = statement.map({ $0 + " " + trimmed }) else { continue }
            lines += 1
            if let specifier = Self.specifier(in: current) {
                read(statement: current[..<specifier.lowerBound], specifier: String(current[specifier]))
                statement = nil
            } else {
                statement = lines < 40 ? current : nil
            }
        }
    }

    private static func startsImport(_ line: Substring) -> Bool {
        line.hasPrefix("import ") || line.hasPrefix("import{")
            || (line.hasPrefix("const ") || line.hasPrefix("let ") || line.hasPrefix("var ")) && line
            .contains("require(")
    }

    /// The range of the first quoted string's contents.
    private static func specifier(in statement: String) -> Range<String.Index>? {
        guard let open = statement.firstIndex(where: { $0 == "'" || $0 == "\"" }) else { return nil }
        let start = statement.index(after: open)
        guard let close = statement[start...].firstIndex(of: statement[open]) else { return nil }
        return start ..< close
    }

    /// The names an import or require statement binds, from the text before its specifier.
    private mutating func read(statement head: Substring, specifier: String) {
        var clause = head.drop { $0 == " " }
        if clause.hasPrefix("import") {
            clause = clause.dropFirst("import".count)
            if let from = clause.range(of: " from", options: .backwards) {
                clause = clause[..<from.lowerBound]
            }
        } else {
            // `const { e, f: g } = require(`: the pattern between the keyword and `=`.
            clause = clause.drop { $0 != " " }.prefix { $0 != "=" }
        }
        let braced = clause.firstIndex(of: "{").map { open in
            clause[clause.index(after: open)...].prefix { $0 != "}" }
        }
        let outside = clause.prefix { $0 != "{" }
        for item in braced?.split(separator: ",") ?? [] {
            let words = item.split(whereSeparator: { $0 == " " || $0 == ":" }).filter { $0 != "type" && $0 != "as" }
            guard let name = words.first, let local = words.last else { continue }
            bind(String(local), name: name == "default" ? String(local) : String(name), specifier: specifier)
        }
        for item in outside.split(separator: ",") {
            let words = item.split(separator: " ").filter { $0 != "type" }
            guard words.count == 1, let local = words.first, !local.hasPrefix("*") else { continue }
            bind(String(local), name: String(local), specifier: specifier)
        }
    }

    private mutating func bind(_ local: String, name: String, specifier: String) {
        guard Self.isName(local), Self.isName(name) else { return }
        origins[local] = Origin(name: name, specifier: specifier)
    }

    // MARK: Python and Go

    /// `import a.b as c` and `from a import b as c`.
    private mutating func readPython(_ text: String) {
        for line in text.split(whereSeparator: \.isNewline) {
            let list: Substring
            if line.hasPrefix("import ") {
                list = line.dropFirst("import ".count)
            } else if line.hasPrefix("from "), let clause = line.range(of: " import ") {
                list = line[clause.upperBound...]
            } else {
                continue
            }
            for item in list.split(separator: ",") {
                let words = item.split(whereSeparator: { " \t()".contains($0) })
                guard words.count == 3, words[1] == "as", let module = words[0].split(separator: ".").last else {
                    continue
                }
                aliases[String(words[2])] = String(module)
            }
        }
    }

    /// `import al "path/x"` and the aliased specs of an `import ( … )` block.
    private mutating func readGo(_ text: String) {
        var inBlock = false
        for line in text.split(whereSeparator: \.isNewline) {
            var spec = line.drop { $0 == " " || $0 == "\t" }
            if inBlock, spec.hasPrefix(")") {
                inBlock = false
                continue
            }
            if !inBlock {
                guard spec.hasPrefix("import ") else { continue }
                spec = spec.dropFirst("import ".count).drop { $0 == " " }
                inBlock = spec.hasPrefix("(")
                spec = inBlock ? spec.dropFirst() : spec
            }
            let words = spec.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard words.count >= 2, let alias = words.first, Self.isName(String(alias)), words[1].hasPrefix("\"")
            else { continue }
            let parts = words[1].filter { $0 != "\"" }.split(separator: "/")
            let isVersion = parts.count > 1 && parts.last?.first == "v" && parts.last?.dropFirst()
                .allSatisfy(\.isNumber) == true
            if let package = isVersion ? parts.dropLast().last : parts.last {
                aliases[String(alias)] = String(package)
            }
        }
    }

    private static func isName(_ text: String) -> Bool {
        guard let first = text.first, !first.isNumber else { return false }
        return text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
    }
}

extension CallResolver {
    /// The SwiftPM module of a Swift file: the directory after the first `Sources` or `Tests` directory of its path,
    /// such as `App` for `Sources/App/Frame.swift`; nil for a path laid out otherwise.
    static func swiftModule(ofPath path: String) -> Substring? {
        let parts = path.split(separator: "/")
        guard let root = parts.firstIndex(where: { $0 == "Sources" || $0 == "Tests" }), root + 2 < parts.count
        else { return nil }
        return parts[root + 1]
    }

    /// The paths, without extensions, of the files that a relative TypeScript or JavaScript specifier names from a
    /// file: `./util` from `src/box.ts` names `src/util` or `src/util/index`. Nil for a package's specifier, such as
    /// `lodash`, which names no analyzed file.
    static func scriptModules(for specifier: String, from path: String) -> Set<String>? {
        guard specifier == "." || specifier == ".." || specifier.hasPrefix("./") || specifier.hasPrefix("../")
        else { return nil }
        var parts = directory(of: path).split(separator: "/")
        for part in specifier.split(separator: "/") {
            if part == ".." {
                _ = parts.popLast()
            } else if part != "." {
                parts.append(part)
            }
        }
        let module = String(scriptStem(of: parts.joined(separator: "/")))
        return [module, module + "/index"]
    }

    /// A TypeScript or JavaScript path without its extension.
    static func scriptStem(of path: String) -> Substring {
        let name = path.split(separator: "/", omittingEmptySubsequences: false).last ?? ""
        guard let dot = name.lastIndex(of: "."),
              scriptExtensions.contains(String(name[name.index(after: dot)...]))
        else { return path[...] }
        return path.dropLast(name.distance(from: dot, to: name.endIndex))
    }

    private static let scriptExtensions: Set<String> = ["cjs", "cts", "js", "jsx", "mjs", "mts", "ts", "tsx"]
}
