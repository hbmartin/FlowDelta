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
        package var scope: Range<Int>?
        package var absolute = false
    }

    /// A glob `use a::*`: the path it reads every name of, and the inline modules it is declared in.
    package struct Glob: Hashable, Sendable {
        package let path: [String]
        package let module: [String]
        package var scope: Range<Int>?
        package var absolute = false
    }

    /// A file's conventional crate identity when no other snapshots are available.
    package static func crate(ofPath path: String) -> String {
        let layout = layout(of: path)
        return layout.root ?? layout.directory
    }

    /// The directory name other crates use for a conventionally located library.
    package static func crateName(ofCrate crate: String) -> String? {
        var parts = crate.split(separator: "/")
        if parts.last == "lib.rs" {
            parts.removeLast()
        }
        guard parts.last == "src" else { return nil }
        parts.removeLast()
        return parts.last.map { $0.replacingOccurrences(of: "-", with: "_") }
    }

    /// A file's conventional module path within its crate.
    package static func module(ofPath path: String) -> [String] {
        layout(of: path).module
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

    package static func pathSegments(_ spelling: String) -> [String] {
        let characters = Array(spelling)
        var result: [String] = []
        var segment = ""
        var depth = 0
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == ":", depth == 0, index + 1 < characters.count, characters[index + 1] == ":" {
                if index + 2 >= characters.count || characters[index + 2] != "<" {
                    if !segment.isEmpty {
                        result.append(identifier(segment))
                    }
                    segment = ""
                }
                index += 2
                continue
            }
            if character == "<" {
                depth += 1
            } else if character == ">", index == 0 || characters[index - 1] != "-" {
                depth = max(0, depth - 1)
            }
            if !character.isWhitespace {
                segment.append(character)
            }
            index += 1
        }
        if !segment.isEmpty {
            result.append(identifier(segment))
        }
        return result
    }

    package static func typeStem(_ type: String) -> String {
        String(type.prefix { $0 != "<" })
    }

    package static func qualifiedTrait(in spelling: String) -> (owner: String, trait: String)? {
        guard spelling.hasPrefix("<"), spelling.hasSuffix(">"),
              let split = spelling.range(of: " as ") else { return nil }
        return (
            String(spelling[spelling.index(after: spelling.startIndex) ..< split.lowerBound]),
            String(spelling[split.upperBound ..< spelling.index(before: spelling.endIndex)])
        )
    }

    package static func trait(of entity: SourceEntity) -> String? {
        qualifiers(of: entity.qualifiedName).dropLast().last.flatMap { qualifiedTrait(in: $0)?.trait }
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
}
