import FlowDeltaCore
import Foundation

/// What a file's imports say about the callees of its calls, read from its text.
struct CallImports: Sendable {
    /// Where a name that a TypeScript, JavaScript or Python file imports comes from.
    struct Origin: Hashable, Sendable {
        /// The name the module exports it by.
        let name: String
        /// The module's specifier, such as `./util` or `lodash`, or Python's module, such as `.helpers` or
        /// `pkg.util`.
        let specifier: String
    }

    /// Each name a TypeScript or JavaScript file imports with `import` or `require`, or a Python file with
    /// `from … import`, by the name it has in the file.
    private(set) var origins: [String: Origin] = [:]
    /// Each module alias and its full import path.
    private(set) var aliases: [String: String] = [:]
    private(set) var callableRequires: [String: String] = [:]

    func binds(_ name: String) -> Bool {
        aliases[name] != nil || origins[name] != nil
    }

    init() {}

    init(text: String, language: SourceLanguage) {
        switch MemberFamily(language) {
        case .script:
            for (statement, isRequire) in MemberImports.scriptModuleStatements(in: text) {
                for (local, exported) in statement.names {
                    origins[local] = Origin(name: exported, specifier: statement.module)
                }
                for namespace in statement.namespaces {
                    aliases[namespace] = statement.module
                    if isRequire {
                        callableRequires[namespace] = statement.module
                    }
                }
            }
        case .python: readPython(text)
        case .go: readGo(text)
        case .swift: break
        }
    }

    // MARK: Python and Go

    /// `import a.b as c`, which gives the module `b` the alias `c`, and `from a import b as c` across a
    /// parenthesized list, which says that `c` is `a`'s `b`, and gives the alias `c` to `b`, should `b` be a module.
    private mutating func readPython(_ text: String) {
        // The module of a `from … import (` list that is still open.
        var open: Substring?
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            let module: Substring
            let list: Substring
            if let current = open {
                module = current
                list = trimmed
            } else if line == trimmed, trimmed.hasPrefix("import ") {
                readPythonAliases(trimmed.dropFirst("import ".count))
                continue
            } else if line == trimmed, trimmed.hasPrefix("from "), let clause = trimmed.range(of: " import ") {
                module = Substring(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5) ..< clause.lowerBound]
                    .filter { $0 != " " })
                list = trimmed[clause.upperBound...]
                open = list.contains("(") ? module : nil
            } else {
                continue
            }
            if list.contains(")") {
                open = nil
            }
            for item in list.split(separator: ",") {
                let words = item.prefix { $0 != "#" }.split(whereSeparator: { " \t()\\".contains($0) })
                guard let name = words.first, Self.isName(String(name)) else { continue }
                let local = words.count == 3 && words[1] == "as" ? words[2] : name
                origins[String(local)] = Origin(name: String(name), specifier: String(module))
                let specifier = String(module)
                let separator = specifier.allSatisfy { $0 == "." } ? "" : "."
                aliases[String(local)] = specifier + separator + name
            }
        }
    }

    /// The aliases of `import a.b as c, d as e`.
    private mutating func readPythonAliases(_ list: Substring) {
        for item in list.split(separator: ",") {
            let words = item.split(whereSeparator: { " \t".contains($0) })
            guard let module = words.first else { continue }
            let local = words.count >= 3 && words[1] == "as" ? words[2] : module
            aliases[String(local)] = String(module)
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
            guard let start = spec.firstIndex(where: { $0 == "\"" || $0 == "`" }) else { continue }
            let delimiter = spec[start]
            let module = spec[spec.index(after: start)...].prefix { $0 != delimiter }
            let explicit = spec[..<start].trimmingCharacters(in: .whitespaces)
            let parts = module.split(separator: "/")
            let last = parts.last ?? ""
            let isVersion = parts.count > 1 && last.first == "v" && last.dropFirst().allSatisfy(\.isNumber)
            let package = isVersion ? parts.dropLast().last ?? "" : last
            let local = explicit.isEmpty ? String(package) : explicit
            guard local != "_", Self.isName(local), !module.isEmpty else { continue }
            aliases[local] = String(module)
        }
    }

    private static func isName(_ text: String) -> Bool {
        guard let first = text.first, !first.isNumber else { return false }
        return text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
    }
}

/// Module-level imports found in the parsed file. Conditional imports can add a possible binding, while an
/// unconditional import replaces the bindings before it.
struct PythonModuleImports: Sendable {
    private struct Binding: Hashable, Sendable {
        let origin: CallImports.Origin?
        let alias: String?
    }

    private var alternatives: [String: Set<Binding>] = [:]
    private(set) var imports = CallImports()

    init(root: SyntaxNode) {
        var pending = root.children.reversed().map { ($0, false) }
        while let (node, conditional) = pending.popLast() {
            switch node.kind {
            case "class_definition", "function_definition", "lambda":
                continue
            case "import_statement", "import_from_statement":
                let declaration = CallImports(text: node.text, language: .python)
                for name in Set(declaration.aliases.keys).union(declaration.origins.keys) {
                    let binding = Binding(origin: declaration.origins[name], alias: declaration.aliases[name])
                    if conditional {
                        alternatives[name, default: []].insert(binding)
                    } else {
                        alternatives[name] = [binding]
                    }
                }
            default:
                let nested = conditional || Self.conditionalKinds.contains(node.kind)
                pending.append(contentsOf: node.children.reversed().map { ($0, nested) })
            }
        }
        for (name, choices) in alternatives where choices.count == 1 {
            guard let binding = choices.first else { continue }
            imports.setPythonBinding(name, origin: binding.origin, alias: binding.alias)
        }
    }

    func isAmbiguous(_ name: String) -> Bool {
        (alternatives[name]?.count ?? 0) > 1
    }

    private static let conditionalKinds: Set<String> = [
        "for_statement", "if_statement", "match_statement", "try_statement", "while_statement", "with_statement"
    ]
}

private extension CallImports {
    mutating func setPythonBinding(_ name: String, origin: Origin?, alias: String?) {
        origins[name] = origin
        aliases[name] = alias
    }
}

struct RevisionPythonImports: Sendable {
    var base: [String: PythonModuleImports] = [:]
    var target: [String: PythonModuleImports] = [:]
}

struct ScopedPythonImport {
    let offset: Int
    let imports: CallImports

    static func inBody(_ body: SyntaxNode) -> [Self] {
        var imports: [Self] = []
        var pending = Array(body.children.reversed())
        while let node = pending.popLast() {
            switch node.kind {
            case "class_definition", "function_definition", "lambda":
                continue
            case "import_statement", "import_from_statement":
                imports.append(Self(
                    offset: node.range.end.utf16Offset,
                    imports: CallImports(text: node.text, language: .python)
                ))
            default:
                pending.append(contentsOf: node.children.reversed())
            }
        }
        return imports
    }
}

extension CallResolver {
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

    /// The files a Python module names from a file, and whether they are exact paths. A relative module names its
    /// file or package from the file's package, each dot past the first going up a level: `..core` from
    /// `app/pkg/sub/run.py` names `app/pkg/core.py` or `app/pkg/core/__init__.py`, and `..` names
    /// `app/pkg/__init__.py`. An absolute module such as `app.util` names any file whose path ends in `app/util.py`
    /// or `app/util/__init__.py`.
    static func pythonModuleFiles(for module: String, from path: String) -> (files: [String], isExact: Bool) {
        let dots = module.prefix { $0 == "." }.count
        let parts = module.dropFirst(dots).split(separator: ".")
        var base: [Substring] = []
        if dots > 0 {
            base = directory(of: path).split(separator: "/")
            base.removeLast(min(dots - 1, base.count))
        }
        let package = (base + parts + ["__init__.py"]).joined(separator: "/")
        let files = parts.isEmpty ? [package] : [(base + parts).joined(separator: "/") + ".py", package]
        return (files, dots > 0)
    }
}
