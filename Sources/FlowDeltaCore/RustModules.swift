/// Where Rust items live: crates by Cargo's layout, modules by file path and inline `mod` blocks, and the names a
/// file's `use` declarations bring in. Read from paths and text alone: `Cargo.toml` and `#[path]` are not read, so
/// a crate is named after its directory.
package enum RustModules {
    /// One name a `use` declaration binds: the full path it names, segment by segment, the name it binds, which is
    /// the path's last segment or its `as` alias, and the inline modules of its file it is declared in, outermost
    /// first, as a `use` binds only in its own module.
    package struct Import: Hashable, Sendable {
        package let path: [String]
        package let local: String
        package var module: [String] = []
    }

    /// A glob `use a::*`: the path it reads every name of, and the inline modules it is declared in.
    package struct Glob: Hashable, Sendable {
        package let path: [String]
        package let module: [String]
    }

    /// The crate a Rust file belongs to (`MemberIndex.rustCrate(ofPath:)`).
    package static func crate(ofPath path: String) -> String {
        MemberIndex.rustCrate(ofPath: path)
    }

    /// The name other crates use for a crate, by Cargo's convention its directory's name with `-` read as `_`, such
    /// as `my_core` for `crates/my-core/src`; nil for a crate at the top of the repository, whose name only
    /// `Cargo.toml` gives.
    package static func crateName(ofCrate crate: String) -> String? {
        var parts = crate.split(separator: "/")
        if parts.last == "src" {
            parts.removeLast()
        }
        guard let name = parts.last, crate.hasSuffix("src") else { return nil }
        return name.replacingOccurrences(of: "-", with: "_")
    }

    /// The module path of a file in its crate: none for the crate root (`lib.rs`, `main.rs` or a file that is a
    /// crate of its own), `a.b` as `["a", "b"]` for `src/a/b.rs` or `src/a/b/mod.rs`.
    package static func module(ofPath path: String) -> [String] {
        let crate = crate(ofPath: path)
        guard crate != path else { return [] }
        let relative = crate.isEmpty ? path : String(path.dropFirst(crate.count + 1))
        var parts = relative.split(separator: "/").map(String.init)
        guard let file = parts.popLast() else { return [] }
        let stem = file.hasSuffix(".rs") ? String(file.dropLast(3)) : file
        if parts.isEmpty, stem == "lib" || stem == "main" {
            return []
        }
        return stem == "mod" ? parts : parts + [stem]
    }

    /// The inline modules an entity is declared in, which its qualified name lists before its types: `tests` for
    /// `tests.helper()` or `tests.Cart.total(&self)`.
    package static func inlineModules(of entity: SourceEntity) -> [String] {
        var qualifiers = qualifiers(of: entity.qualifiedName)
        guard !qualifiers.isEmpty else { return [] }
        qualifiers.removeLast()
        return Array(qualifiers.dropLast(min(entity.resolvedContainerPath.count, qualifiers.count)))
    }

    /// The module an entity is declared in, from its crate's root.
    package static func module(of entity: SourceEntity) -> [String] {
        module(ofPath: entity.path) + inlineModules(of: entity)
    }

    /// The dot-separated parts of a qualified name, leaving dots inside `<…>` and `(…)` alone.
    private static func qualifiers(of name: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        for character in name {
            switch character {
            case "<", "(", "[":
                depth += 1
            case ">", ")", "]":
                depth = max(depth - 1, 0)
            case "." where depth == 0:
                parts.append(current)
                current = ""
                continue
            default:
                break
            }
            current.append(character)
        }
        parts.append(current)
        return parts
    }

    // MARK: Imports

    /// The names a file's `use` and `extern crate` declarations bind, and the paths its glob imports (`use a::*`)
    /// bring every name of, in source order, each with the inline `mod` blocks it is declared in. Comments are
    /// skipped; a declaration can span lines.
    package static func imports(in text: String) -> (names: [Import], globs: [Glob]) {
        var names: [Import] = []
        var globs: [Glob] = []
        for (module, declaration) in declarations(in: text) {
            var tokens = declaration[...]
            if tokens.first == "extern", tokens.dropFirst().first == "crate" {
                tokens = tokens.dropFirst(2)
                guard let crate = tokens.first else { continue }
                let local = tokens.dropFirst().first == "as" ? tokens.dropFirst(2).first ?? crate : crate
                if local != "_" {
                    names.append(Import(path: [crate], local: local, module: module))
                }
                continue
            }
            guard tokens.first == "use" else { continue }
            var parser = UseTreeParser(tokens: Array(tokens.dropFirst()))
            parser.parse(prefix: [])
            names += parser.names.map { Import(path: $0.path, local: $0.local, module: module) }
            globs += parser.globs.map { Glob(path: $0, module: module) }
        }
        return (names, globs)
    }

    /// The token lists of the `use` and `extern crate` declarations, without their visibility and `;`, each with
    /// the names of the `mod` blocks around it. A `use` inside a function counts toward the function's module.
    private static func declarations(in text: String) -> [(module: [String], tokens: [String])] {
        var result: [(module: [String], tokens: [String])] = []
        var current: [String]?
        let tokens = tokens(of: text)
        var depth = 0
        // The open `mod name {` blocks, outermost first, with the brace depth inside each.
        var modules: [(name: String, depth: Int)] = []
        for (index, token) in tokens.enumerated() {
            if var open = current {
                if token == ";" {
                    result.append((modules.map(\.name), open))
                    current = nil
                    continue
                }
                if open != ["extern"] || token == "crate" {
                    open.append(token)
                    current = open
                    continue
                }
                // `extern "C" { … }` or `extern fn`: no declaration; the token is read as any other.
                current = nil
            }
            switch token {
            case "use", "extern":
                current = [token]
            case "{":
                depth += 1
                if index >= 2, tokens[index - 2] == "mod" {
                    modules.append((tokens[index - 1], depth))
                }
            case "}":
                if modules.last?.depth == depth {
                    modules.removeLast()
                }
                depth = max(depth - 1, 0)
            default:
                break
            }
        }
        return result
    }

    /// Identifiers and the punctuation a use tree needs (`::`, `{`, `}`, `,`, `*`, `;`), outside comments, strings
    /// and character literals.
    private static func tokens(of text: String) -> [String] {
        var tokens: [String] = []
        let characters = Array(text.unicodeScalars)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : " "
            if let end = endOfTrivia(in: characters, at: index) {
                index = end
            } else if character == ":", next == ":" {
                tokens.append("::")
                index += 2
            } else if "{},*;".unicodeScalars.contains(character) {
                tokens.append(String(character))
                index += 1
            } else if character == "r", next == "#" {
                // A raw identifier `r#match` reads as `match`; a raw string's quote is skipped next.
                index += 2
            } else if character == "_" || character.properties.isAlphabetic {
                var end = index
                while end < characters.count,
                      characters[end] == "_" || characters[end].properties.isAlphabetic
                      || ("0" ... "9").contains(characters[end])
                {
                    end += 1
                }
                tokens.append(String(String.UnicodeScalarView(characters[index ..< end])))
                index = end
            } else {
                // A boundary that is no part of a use tree, such as `(` in `pub(crate)` or `=` in an expression.
                if character == "=" || character == "(" || character == ")" {
                    tokens.append(String(character))
                }
                index += 1
            }
        }
        return tokens
    }

    /// The index past the comment, string or character literal that starts at `index`, or nil when none does.
    private static func endOfTrivia(in characters: [Unicode.Scalar], at start: Int) -> Int? {
        let character = characters[start]
        let next = start + 1 < characters.count ? characters[start + 1] : " "
        var index = start
        if character == "/", next == "/" {
            while index < characters.count, characters[index] != "\n" {
                index += 1
            }
            return index
        }
        if character == "/", next == "*" {
            index += 2
            while index + 1 < characters.count, !(characters[index] == "*" && characters[index + 1] == "/") {
                index += 1
            }
            return index + 2
        }
        if character == "'", start + 2 < characters.count, characters[start + 2] == "'" || next == "\\" {
            // A character literal such as `'{'` or `'\''`; a lifetime such as `'a` has no closing quote.
            index += next == "\\" ? 3 : 1
            while index < characters.count, characters[index] != "'" {
                index += 1
            }
            return index + 1
        }
        guard character == "\"" else { return nil }
        index += 1
        while index < characters.count, characters[index] != "\"" {
            index += characters[index] == "\\" ? 2 : 1
        }
        return index + 1
    }

    /// Reads one use tree: `a::b`, `a::b as c`, `a::*` and `a::{…}` lists, nested.
    private struct UseTreeParser {
        let tokens: [String]
        var position = 0
        var names: [Import] = []
        var globs: [[String]] = []

        init(tokens: [String]) {
            self.tokens = tokens
        }

        mutating func parse(prefix: [String]) {
            var path = prefix
            if peek == "::" {
                position += 1
            }
            while let token = peek {
                if token == "{" {
                    position += 1
                    while let next = peek, next != "}" {
                        if next == "," {
                            position += 1
                            continue
                        }
                        parse(prefix: path)
                    }
                    position += 1
                    return
                }
                if token == "*" {
                    position += 1
                    globs.append(path)
                    return
                }
                guard isName(token) else { return }
                position += 1
                if peek == "::" {
                    position += 1
                    path.append(token)
                    continue
                }
                var full = path + [token]
                var local = token
                if token == "self", !path.isEmpty {
                    full = path
                    local = path[path.count - 1]
                }
                if peek == "as", let alias = tokens[safe: position + 1] {
                    position += 2
                    local = alias
                }
                if local != "_", local != "self" {
                    names.append(Import(path: full, local: local))
                }
                return
            }
        }

        private var peek: String? {
            tokens[safe: position]
        }

        private func isName(_ token: String) -> Bool {
            guard let first = token.unicodeScalars.first else { return false }
            return first == "_" || first.properties.isAlphabetic
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
