/// Rust types: what a type name means where a reader is, which type an `impl` extends, and which files' types a
/// reader can name.
extension MemberIndex {
    /// The full path of the Rust type that a type name means where the scope is, as `resolve(type:in:)` describes.
    func resolveRustType(_ name: String, in scope: MemberScope) -> [String]? {
        let module = RustModules.module(ofPath: scope.path) + scope.rustInlineModule
        let imports = reader(forPath: scope.path, side: scope.side)?.rustFacts?.imports.filter {
            $0.module == scope.rustInlineModule && ($0.scope?.contains(scope.rustOffset ?? -1) ?? true)
        } ?? []
        let written = RustModules.pathSegments(name)
        guard let qualified = Self.rustExpandingImports(written, imports: imports) else { return nil }
        let canonical = Self.rustTypePath(qualified, in: module)
        guard let spelling = canonical.last else { return nil }
        let stem = RustModules.typeStem(spelling)
        let known = propertyTables(for: scope).types[.rust]?[stem] ?? []
        if known.contains(canonical) || known.contains(canonical.dropLast() + [stem]) {
            return canonical
        }
        let crateRelative = Array(qualified.dropFirst())
        if declaresRustType(crateRelative, inCrates: otherRustCrates(namedBy: qualified, from: scope), from: scope) {
            return crateRelative
        }
        guard qualified.count == 1, known.count == 1, let match = known.first else { return nil }
        return match.dropLast() + [spelling]
    }

    /// The crates other than the reader's own that the first segment of a path of several names: the crates of that
    /// name, or, when no crate goes by it, the libraries of the reader's packages whose names the layout does not give
    /// (`RustModules.Index.unnamedPackageLibraries(of:)`), as a binary names its package's library by the package's
    /// name. Empty for a `crate`, `self` or `super` path.
    func otherRustCrates(namedBy path: [String], from scope: MemberScope) -> Set<String> {
        guard let head = path.first, path.count > 1, !["crate", "self", "super"].contains(head),
              let modules = rustModules[scope.side]
        else { return [] }
        let own = Set(modules.modules(at: scope.path).map(\.crate))
        let named = modules.externalCrates[head, default: []]
        return named.isEmpty ? Set(own.flatMap(modules.unnamedPackageLibraries(of:))) : named.subtracting(own)
    }

    /// Whether a file of one of the crates declares the Rust type at the path, as written or, for a specialization
    /// such as `Pair<u8>`, by its name alone.
    func declaresRustType(_ typePath: [String], inCrates crates: Set<String>, from scope: MemberScope) -> Bool {
        guard let modules = rustModules[scope.side], let last = typePath.last, !crates.isEmpty else { return false }
        let definitions = propertyTables(for: scope).definitionScopes[.rust] ?? [:]
        let nominal = Array(typePath.dropLast()) + [RustModules.typeStem(last)]
        return definitions[typePath, default: []].union(definitions[nominal, default: []]).contains { definition in
            modules.modules(at: definition.path).contains { crates.contains($0.crate) }
        }
    }

    /// A Rust path with its first segment replaced, while it is the name of one of the `use` declarations given, by
    /// the path that declaration names, the innermost declaration first: `["cart", "Cart"]` for `Cart` after
    /// `use cart::Cart`, keeping type arguments (`Cart<u8>`). A declaration whose own path starts with the name it
    /// binds, such as `use parse::parse`, binds an item of a module of that name, so `parse::Parser` still names
    /// that module's type. Nil when the declarations name each other in a cycle.
    static func rustExpandingImports(_ segments: [String], imports: [RustModules.Import]) -> [String]? {
        var qualified = segments
        var visited: Set<String> = []
        while let head = qualified.first,
              let binding = imports.filter({ $0.local == RustModules.typeStem(head) }).min(by: {
                  ($0.scope?.count ?? Int.max) < ($1.scope?.count ?? Int.max)
              }), binding.path.first != RustModules.typeStem(head)
        {
            guard visited.insert(head).inserted, let tail = binding.path.last else { return nil }
            let generic = String(head.dropFirst(RustModules.typeStem(head).count))
            qualified = binding.path.dropLast() + [tail + generic] + qualified.dropFirst()
        }
        return qualified
    }

    /// The full path of the type a Rust entity is or is declared in, as `typePath(of:)` gives it, except that a
    /// member's `impl` type is named through the `use` declarations in scope where the member is.
    static func rustTypePath(of entity: SourceEntity, imports: [RustModules.Import]) -> [String] {
        guard entity.kind != .type, entity.kind != .typeExtension, let owner = entity.resolvedContainerPath.last
        else { return typePath(of: entity) }
        let inline = RustModules.inlineModules(of: entity)
        let offset = entity.range.start.utf16Offset
        let visible = imports.filter { $0.module == inline && ($0.scope?.contains(offset) ?? true) }
        let written = RustModules.pathSegments(owner)
        return rustTypePath(
            rustExpandingImports(written, imports: visible) ?? written,
            in: RustModules.module(of: entity)
        )
    }

    /// The path from its crate's root of a Rust path written in `module`: `crate::` starts at the root, `self::` at
    /// `module` and each `super::` one module out; any other path starts in `module`.
    static func rustTypePath(_ segments: [String], in module: [String]) -> [String] {
        switch segments.first {
        case "crate": return Array(segments.dropFirst())
        case "self": return module + segments.dropFirst()
        case "super":
            let levels = segments.prefix { $0 == "super" }.count
            return Array(module.dropLast(levels)) + segments.dropFirst(levels)
        default: return module + segments
        }
    }

    /// Whether a Rust declaration in `path` is in a crate the reader can name it in: its own, by a path or a `use`,
    /// or, for a binary, test, example or bench, its package's library (`RustModules.Index.packageLibraries(of:)`),
    /// by the package's name. A type of the reader's own crates hides the library's type of the same path, `typePath`
    /// when given, as the reader's own names mean its own. Visibility (`pub`) is not modelled. A reader outside test
    /// paths ignores declarations in test paths.
    package func canSeeRustDeclaration(in path: String, from scope: MemberScope, type typePath: [String]? = nil)
        -> Bool
    {
        guard scope.isTest || !SourcePathRole.isTest(path) else { return false }
        guard let modules = rustModules[scope.side] else {
            return Self.rustCrate(ofPath: path) == Self.rustCrate(ofPath: scope.path)
        }
        let own = Set(modules.modules(at: scope.path).map(\.crate))
        let declaring = Set(modules.modules(at: path).map(\.crate))
        guard own.isDisjoint(with: declaring) else { return true }
        let libraries = Set(own.flatMap(modules.packageLibraries(of:)))
        return !libraries.isDisjoint(with: declaring)
            && typePath.map { !declaresRustType($0, inCrates: own, from: scope) } != false
    }

    package static func rustCrate(ofPath path: String) -> String {
        RustModules.crate(ofPath: path)
    }
}
