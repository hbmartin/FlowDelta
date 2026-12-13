/// Rust types: what a type name means where a reader is, which type an `impl` extends, and which files' types a
/// reader can name.
extension MemberIndex {
    /// The crate and module-relative path of the Rust type named at this site.
    package func rustTypeOrigin(_ name: String, in scope: MemberScope) -> RustModules.Module? {
        guard let index = rustModules[scope.side] else { return nil }
        let written = RustModules.pathSegments(name)
        let imports = reader(forPath: scope.path, side: scope.side)?.rustFacts?.imports.filter {
            $0.module == scope.rustInlineModule && ($0.scope?.contains(scope.rustOffset ?? -1) ?? true)
        } ?? []
        let own = index.modules(at: scope.path)
        let ownCrates = Set(own.map(\.crate))
        let libraries = Set(ownCrates.flatMap(index.packageLibraries(of:)))
        var origins: Set<RustModules.Module> = []
        for location in own {
            let module = location.path + scope.rustInlineModule
            guard let expansion = RustModules.expandImports(
                written,
                imports: imports,
                absolute: name.hasPrefix("::"),
                qualifier: written.count > 1,
                localModule: { index.declaresModule(.init(crate: location.crate, path: module + [$0])) }
            ), let head = expansion.path.first
            else { continue }
            let path = expansion.path
            let canonical = Self.rustTypePath(path, in: module)
            let localHead = !expansion.absolute
                && index.declaresModule(.init(crate: location.crate, path: module + [head]))
            let otherCrates = path.count > 1 && !localHead && !["crate", "self", "super"].contains(head)
                ? index.externalCrates[head, default: []].subtracting(ownCrates) : []
            if expansion.absolute || !otherCrates.isEmpty {
                let relative = Array(path.dropFirst())
                for crate in otherCrates where declaresRustType(relative, inCrates: [crate], from: scope) {
                    origins.insert(.init(crate: crate, path: relative))
                }
                continue
            }
            if declaresRustType(canonical, inCrates: [location.crate], from: scope) {
                origins.insert(.init(crate: location.crate, path: canonical))
                continue
            }
            let available = scope.rustInlineModule.isEmpty ? libraries : []
            if path.count == 1, let spelling = canonical.last {
                let stem = RustModules.typeStem(spelling)
                let known = propertyTables(for: scope).types[.rust]?[stem] ?? []
                for candidate in known {
                    let resolved = Array(candidate.dropLast()) + [spelling]
                    for crate in Set([location.crate]).union(available)
                        where declaresRustType(candidate, inCrates: [crate], from: scope)
                    {
                        origins.insert(.init(crate: crate, path: resolved))
                    }
                }
            }
        }
        return origins.count == 1 ? origins.first : nil
    }

    func resolveRustType(_ name: String, in scope: MemberScope) -> [String]? {
        rustTypeOrigin(name, in: scope)?.path
    }

    package func isRustCrate(_ crate: String, at path: String, side: Side) -> Bool {
        rustModules[side]?.modules(at: path).contains { $0.crate == crate } ?? (Self.rustCrate(ofPath: path) == crate)
    }

    func sameRustCrate(in path: String, as scope: MemberScope) -> Bool {
        guard scope.isTest || !SourcePathRole.isTest(path) else { return false }
        guard let modules = rustModules[scope.side] else {
            return Self.rustCrate(ofPath: path) == Self.rustCrate(ofPath: scope.path)
        }
        let own = Set(modules.modules(at: scope.path).map(\.crate))
        return modules.modules(at: path).contains { own.contains($0.crate) }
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

    /// The full path of the type a Rust entity is or is declared in, as `typePath(of:)` gives it, except that a
    /// member's `impl` type is named through the `use` declarations in scope where the member is.
    static func rustTypePath(of entity: SourceEntity, facts: RustModules.FileFacts) -> [String] {
        guard entity.kind != .type, entity.kind != .typeExtension, let owner = entity.resolvedContainerPath.last
        else { return typePath(of: entity) }
        let inline = RustModules.inlineModules(of: entity)
        let offset = entity.range.start.utf16Offset
        let visible = facts.imports.filter { $0.module == inline && ($0.scope?.contains(offset) ?? true) }
        let written = RustModules.pathSegments(RustModules.receiverPointee(owner))
        let expansion = RustModules.expandImports(
            written,
            imports: visible,
            qualifier: written.count > 1,
            localModule: { facts.declaredModules.contains(inline + [$0]) }
        )
        return rustTypePath(expansion?.path ?? written, in: RustModules.module(of: entity))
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
