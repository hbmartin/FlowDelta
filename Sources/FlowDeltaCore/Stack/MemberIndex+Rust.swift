/// Rust types: what a type name means where a reader is, which type an `impl` extends, and which files' types a
/// reader can name.
extension MemberIndex {
    /// The crate and module-relative path of the Rust type named at this site.
    package func rustTypeOrigin(_ name: String, in scope: MemberScope) -> RustModules.Module? {
        guard let index = rustModules[scope.side] else { return nil }
        let imports = visibleRustImports(in: scope)
        var origins: Set<RustModules.Module> = []
        for location in index.modules(at: scope.path) {
            origins.formUnion(rustTypeOrigins(
                name,
                imports: imports,
                in: .init(crate: location.crate, path: location.path + scope.rustInlineModule),
                libraries: scope.rustInlineModule.isEmpty ? index.packageLibraries(of: location.crate) : [],
                on: scope.side,
                includingTests: scope.isTest
            ))
        }
        return agreedRustOrigin(origins, on: scope.side, includingTests: scope.isTest)
    }

    package func rustResultOrigin(_ result: RustResultType, from reader: MemberScope) -> RustModules.Module? {
        guard reader.side == result.scope.side else { return nil }
        return rustResultOrigin(result, includingTests: reader.isTest)
    }

    func rustResultOrigin(_ result: RustResultType, includingTests: Bool) -> RustModules.Module? {
        let side = result.scope.side
        guard let index = rustModules[side] else { return nil }
        if result.spelling == "Self" {
            return result.scope.typePath.isEmpty ? nil : result.owner
        }
        let origins = rustTypeOrigins(
            RustModules.receiverPointee(result.spelling),
            imports: visibleRustImports(in: result.scope),
            in: result.module,
            libraries: result.scope.rustInlineModule.isEmpty ? index.packageLibraries(of: result.module.crate) : [],
            on: side,
            includingTests: includingTests
        )
        return agreedRustOrigin(origins, on: side, includingTests: includingTests)
    }

    /// The `use` declarations of the scope's file that bind names where the scope is: those of its inline module,
    /// and of the blocks around its offset.
    private func visibleRustImports(in scope: MemberScope) -> [RustModules.Import] {
        reader(forPath: scope.path, side: scope.side)?.rustFacts?.imports.filter { binding in
            binding.module == scope.rustInlineModule && (binding.scope?.contains(scope.rustOffset ?? -1) ?? true)
        } ?? []
    }

    /// The Rust types that a path written in a module of a crate names: the type declared at the path, once the
    /// visible `use` declarations expand it and the index places its qualifier, or else the types of its last
    /// segment's stem that a glob or a re-export can bring to a path that declares none. A bare name reads its own
    /// crate and `libraries`, its package's; a qualified path reads the crates its qualifier names, when that starts
    /// at `crate`, `self`, `super`, a module the reader's declares or a crate of the analyzed files.
    private func rustTypeOrigins(
        _ spelling: String,
        imports: [RustModules.Import],
        in module: RustModules.Module,
        libraries: Set<String>,
        on side: Side,
        includingTests: Bool
    ) -> Set<RustModules.Module> {
        guard let index = rustModules[side] else { return [] }
        let written = RustModules.pathSegments(spelling)
        guard let expansion = RustModules.expandImports(
            written,
            imports: imports,
            absolute: spelling.hasPrefix("::"),
            qualifier: written.count > 1,
            localModule: { index.declaresModule(.init(crate: module.crate, path: module.path + [$0])) },
            importsModule: { index.importsModule($0, from: module) }
        ), let name = expansion.path.last
        else { return [] }
        let qualifier = Array(expansion.path.dropLast())
        let owners = index.qualifierModules(qualifier, from: module, imports: [], absolute: expansion.absolute)
        let exact = owners.map { RustModules.Module(crate: $0.crate, path: $0.path + [name]) }.filter {
            declaresRustType($0.path, inCrates: [$0.crate], on: side, includingTests: includingTests)
        }
        guard exact.isEmpty else { return Set(exact) }
        let crates: Set<String>
        if qualifier.isEmpty {
            crates = expansion.absolute ? [] : Set([module.crate]).union(libraries)
        } else {
            guard index.placesHead(of: qualifier, absolute: expansion.absolute, from: module) else { return [] }
            crates = Set(owners.map(\.crate))
        }
        return rustTypes(named: name, inCrates: crates, on: side, includingTests: includingTests)
    }

    /// The types of the name's stem that the crates declare, wherever in them, each spelled as the name is.
    private func rustTypes(
        named spelling: String, inCrates crates: Set<String>, on side: Side, includingTests: Bool
    ) -> Set<RustModules.Module> {
        let tables = declarations(side).tables(includingTests: includingTests)
        var origins: Set<RustModules.Module> = []
        for candidate in tables.types[.rust]?[RustModules.typeStem(spelling)] ?? [] {
            let resolved = Array(candidate.dropLast()) + [spelling]
            for crate in crates
                where declaresRustType(candidate, inCrates: [crate], on: side, includingTests: includingTests)
            {
                origins.insert(.init(crate: crate, path: resolved))
            }
        }
        return origins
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

    func resolveRustType(_ name: String, in scope: MemberScope) -> [String]? {
        rustTypeOrigin(name, in: scope)?.path
    }

    package func isRustCrate(_ crate: String, at path: String, side: Side) -> Bool {
        rustModules[side]?.modules(at: path).contains { $0.crate == crate } ?? (Self.rustCrate(ofPath: path) == crate)
    }

    func sameRustCrate(in path: String, as scope: MemberScope) -> Bool {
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
    func declaresRustType(_ typePath: [String], inCrates crates: Set<String>, from scope: MemberScope) -> Bool {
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
    /// member's `impl` type is named through the `use` declarations in scope where the member is.
    static func rustTypePath(of entity: SourceEntity, facts: RustModules.FileFacts?, module: [String]) -> [String] {
        if entity.kind == .type || entity.kind == .typeExtension {
            return module + [RustModules.identifier(entity.name)]
        }
        guard let owner = entity.resolvedContainerPath.last else { return [] }
        let inline = RustModules.inlineModules(of: entity)
        let offset = entity.range.start.utf16Offset
        let visible = facts?.imports.filter { $0.module == inline && ($0.scope?.contains(offset) ?? true) } ?? []
        let written = RustModules.pathSegments(RustModules.receiverPointee(owner))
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

    package static func rustCrate(ofPath path: String) -> String {
        RustModules.crate(ofPath: path)
    }
}

extension RustModules.Index {
    /// Whether a path's head says where in the analyzed files the path starts: a crate's name for an absolute path,
    /// and otherwise `crate`, `self`, `super`, a module that `module` declares or the name of another crate of the
    /// analyzed files. Any other head, such as `std`, leads outside them, where `qualifierModules` only guesses a
    /// module, so the path says nothing about their types.
    func placesHead(of path: [String], absolute: Bool, from module: RustModules.Module) -> Bool {
        guard let head = path.first else { return false }
        return absolute || ["crate", "self", "super"].contains(head)
            || declaresModule(.init(crate: module.crate, path: module.path + [head]))
            || !externalCrates[head, default: []].subtracting([module.crate]).isEmpty
    }
}
