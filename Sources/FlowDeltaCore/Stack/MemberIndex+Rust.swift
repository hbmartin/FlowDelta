/// Rust types: what a type name means where a reader is, which type an `impl` extends, and which files' types a
/// reader can name.
package extension MemberIndex {
    /// The crate and module-relative path of the Rust type named at this site.
    func rustTypeOrigin(_ name: String, in scope: MemberScope) -> RustModules.Module? {
        agreedRustOrigin(rustTypeOrigins(name, in: scope), on: scope.side, includingTests: scope.isTest)
    }

    func rustTypeOrigins(_ name: String, in scope: MemberScope) -> Set<RustModules.Module> {
        Set(rustTypeOriginsByModule(name, in: scope).values.joined())
    }

    /// The origins of the Rust type named at this site, by each module that compiles the site, as a library and a
    /// binary that share a file can each name a type of their own, or one of them its own and the other a re-export.
    func rustTypeOriginsByModule(
        _ name: String, in scope: MemberScope
    ) -> [RustModules.Module: Set<RustModules.Module>] {
        guard let index = rustModules[scope.side] else { return [:] }
        var origins: [RustModules.Module: Set<RustModules.Module>] = [:]
        for location in index.modules(at: scope.path) {
            let module = RustModules.Module(crate: location.crate, path: location.path + scope.rustInlineModule)
            let named = typeNames(on: scope.side).rustTypeOrigins(name, in: module, from: scope)
            origins[module, default: []].formUnion(named)
        }
        return origins
    }

    func rustResultOrigins(_ result: RustResultType, from reader: MemberScope) -> Set<RustModules.Module> {
        guard reader.side == result.scope.side else { return [] }
        return result.origins.filter { declaresRustType($0.path, inCrates: [$0.crate], from: reader) }
    }

    func rustResultOrigin(_ result: RustResultType, from reader: MemberScope) -> RustModules.Module? {
        agreedRustOrigin(rustResultOrigins(result, from: reader), on: reader.side, includingTests: reader.isTest)
    }

    internal func rustResultOrigin(_ result: RustResultType, includingTests: Bool) -> RustModules.Module? {
        let accessible = result.origins.filter {
            declaresRustType($0.path, inCrates: [$0.crate], on: result.scope.side, includingTests: includingTests)
        }
        return agreedRustOrigin(accessible, on: result.scope.side, includingTests: includingTests)
    }

    /// The one type that the origins are: the only one, or one declaration that several crates include, as a library
    /// and a binary both include a file of `src/`, by its smallest crate. Types at different paths, and types that
    /// different files declare at one path of different crates, are several, which is nil.
    private func agreedRustOrigin(
        _ origins: Set<RustModules.Module>, on side: Side, includingTests: Bool
    ) -> RustModules.Module? {
        guard origins.count > 1 else { return origins.first }
        let files = Set(origins.map { origin in
            rustTypeFiles(origin.path, inCrates: [origin.crate], on: side, includingTests: includingTests)
        })
        guard Set(origins.map(\.path)).count == 1, files.count == 1 else { return nil }
        return origins.min { $0.crate < $1.crate }
    }

    internal func resolveRustType(_ name: String, in scope: MemberScope) -> [String]? {
        rustTypeOrigin(name, in: scope)?.path
    }

    func isRustCrate(_ crate: String, at path: String, side: Side) -> Bool {
        rustModules[side]?.modules(at: path).contains { $0.crate == crate } ?? (Self.rustCrate(ofPath: path) == crate)
    }

    internal func sameRustCrate(in path: String, as scope: MemberScope) -> Bool {
        guard scope.isTest || !(rustModules[scope.side]?.isTest(path) ?? SourcePathRole.isTest(path)) else {
            return false
        }
        guard let modules = rustModules[scope.side] else {
            return Self.rustCrate(ofPath: path) == Self.rustCrate(ofPath: scope.path)
        }
        let own = Set(modules.modules(at: scope.path).map(\.crate))
        return modules.modules(at: path).contains { own.contains($0.crate) }
    }

    /// Whether a file of one of the crates declares the Rust type at the path, as written or, for a specialization
    /// such as `Pair<u8>`, by its name alone.
    internal func declaresRustType(
        _ typePath: [String],
        inCrates crates: Set<String>,
        from scope: MemberScope
    ) -> Bool {
        declaresRustType(typePath, inCrates: crates, on: scope.side, includingTests: scope.isTest)
    }

    private func declaresRustType(
        _ typePath: [String], inCrates crates: Set<String>, on side: Side, includingTests: Bool
    ) -> Bool {
        guard let modules = rustModules[side], !crates.isEmpty else { return false }
        return rustTypeDefinitions(typePath, on: side, includingTests: includingTests).contains { definition in
            modules.modules(at: definition.path).contains { crates.contains($0.crate) }
        }
    }

    /// The files of the crates that declare the Rust type at the path, as `declaresRustType` reads it.
    private func rustTypeFiles(
        _ typePath: [String], inCrates crates: Set<String>, on side: Side, includingTests: Bool
    ) -> Set<String> {
        guard let modules = rustModules[side] else { return [] }
        let files = rustTypeDefinitions(typePath, on: side, includingTests: includingTests).map(\.path)
        return Set(files.filter { path in modules.modules(at: path).contains { crates.contains($0.crate) } })
    }

    private func rustTypeDefinitions(_ typePath: [String], on side: Side, includingTests: Bool) -> Set<MemberScope> {
        guard let last = typePath.last else { return [] }
        let definitions = declarations(side).tables(includingTests: includingTests).definitionScopes[.rust] ?? [:]
        let nominal = Array(typePath.dropLast()) + [RustModules.typeStem(last)]
        return definitions[typePath, default: []].union(definitions[nominal, default: []])
    }

    /// The full path of the type a Rust entity is or is declared in, as `typePath(of:)` gives it, except that a
    /// member's `impl` type is named through the `use` declarations in scope where the member is, and, where the
    /// crates compiling it are of Rust 2015 (`absoluteAtRoot`), a type that starts with `::` from the crate root.
    internal static func rustTypePath(
        of entity: SourceEntity,
        facts: RustModules.FileFacts?,
        module: [String],
        absoluteAtRoot: Bool = false
    ) -> [String] {
        if entity.kind == .type || entity.kind == .typeExtension {
            return module + [RustModules.identifier(entity.name)]
        }
        guard let owner = entity.resolvedContainerPath.last else { return [] }
        let inline = RustModules.inlineModules(of: entity)
        let offset = entity.range.start.utf16Offset
        let visible = facts?.imports.filter { $0.module == inline && ($0.scope?.contains(offset) ?? true) } ?? []
        let pointee = RustModules.receiverPointee(owner)
        // A path that starts with `::` begins at the crate root in Rust 2015, as one that starts with `crate::` does.
        let written = (absoluteAtRoot && pointee.hasPrefix("::") ? ["crate"] : []) + RustModules.pathSegments(pointee)
        let expansion = RustModules.expandImports(
            written,
            imports: visible,
            qualifier: written.count > 1,
            localModule: { facts?.declaredModules.contains(inline + [$0]) == true }
        )
        return rustTypePath(expansion?.path ?? written, in: module)
    }

    /// The path from its crate's root of a Rust path written in `module`: `crate::` starts at the root, `self::` at
    /// `module` and each `super::` one module out; any other path starts in `module`.
    internal static func rustTypePath(_ segments: [String], in module: [String]) -> [String] {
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
    func canSeeRustDeclaration(in path: String, from scope: MemberScope, type typePath: [String]? = nil)
        -> Bool
    {
        guard scope.isTest || !(rustModules[scope.side]?.isTest(path) ?? SourcePathRole.isTest(path)) else {
            return false
        }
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

    static func rustCrate(ofPath path: String) -> String {
        RustModules.crate(ofPath: path)
    }
}
