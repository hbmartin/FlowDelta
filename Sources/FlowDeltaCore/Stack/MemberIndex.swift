/// The members and types that a revision's analyzed files declare on each side, unchanged entities included, and a
/// `MemberReader` for each side of each path: what member references and call resolution classify receivers and
/// look up declaring types with.
///
/// A type's members are the declarations in its own body and its method entities, as `MemberReferences` describes.
/// A function declared inside another callable declares no member.
///
/// Types are known by their full paths (`typePath(of:)`), such as `["FeatureA", "State"]`, so that types which share a
/// last name stay apart; `resolve(type:in:)` says which one a name means where a reader is, and
/// `canSee(type:in:from:named:)` whether the reader can name the type that a given file declares or extends.
package struct MemberIndex: Sendable {
    /// A side of the revision.
    package enum Side: Hashable, Sendable {
        case base, target
    }

    /// Receiver facts never mix declarations from different revisions.
    private let typeNames: [Side: MemberTypeNames]
    /// What the base and the target declare.
    private let base: Declarations
    private let target: Declarations
    /// Each path's entities on each side, in file order, whichever files' changes hold them.
    private let entitiesByPath: [Side: [String: [SourceEntity]]]
    /// Each path's reader on each side, of its entities and of the snapshot whose path it is.
    let readers: [Side: [String: MemberReader]]
    let swiftProtocols: [Side: [String: [SourceEntity]]]
    /// Each path's protocol and extension bodies on each side.
    private let swiftContainers: [Side: [String: SwiftMemberContainers]]
    let localScriptClasses: ScriptLocalClassIndex
    let scriptModulePaths: [Side: ScriptModulePaths]
    struct PythonDeclarations {
        let types: [[String]: [SourceEntity]]
        let methods: [[String]: [String: [SourceEntity]]]

        init(_ entities: [SourceEntity]) {
            types = Dictionary(grouping: entities.filter { $0.kind == .type }, by: MemberIndex.typePath(of:))
            methods = Dictionary(grouping: entities.filter { $0.kind == .method }, by: MemberIndex.typePath(of:))
                .mapValues { Dictionary(grouping: $0, by: \.name) }
        }
    }

    let pythonDeclarations: [Side: [String: PythonDeclarations]]
    let pythonNamespaces: [Side: [String: PythonPackageBindings]]
    package let rustModules: [Side: RustModules.Index]
    let pythonModuleCandidates: [Side: [String: Set<String>]]

    struct LocatedProperty: Hashable, Sendable {
        let scope: MemberScope
        let type: MemberPropertyType
    }

    /// Indexes snapshots and entity changes independently of function deltas and diagnostics.
    package init(files: [FileFlowDelta]) {
        // A path's entities and snapshot go together, even when a file that comes first holds an entity moved out of
        // that path: an added file's change can hold the base side of an entity from the file it moved out of.
        var snapshots: [Side: [String: SourceSnapshot]] = [:]
        var entities: [Side: [String: [SourceEntity]]] = [:]
        for file in files {
            for (side, snapshot) in [(Side.base, file.comparison.old), (.target, file.comparison.new)] {
                if let snapshot, snapshots[side]?[snapshot.path] == nil {
                    snapshots[side, default: [:]][snapshot.path] = snapshot
                }
            }
            for change in file.entityChanges {
                if let old = change.old {
                    entities[.base, default: [:]][old.path, default: []].append(old)
                }
                if let new = change.new {
                    entities[.target, default: [:]][new.path, default: []].append(new)
                }
            }
        }
        rustModules = snapshots.mapValues { RustModules.Index(snapshots: Array($0.values)) }
        let pythonNamespaces = PythonPackageBindings.byRevision(snapshots)
        self.pythonNamespaces = pythonNamespaces
        pythonDeclarations = Self.indexPythonDeclarations(entities, namespaces: pythonNamespaces)
        let captureIndices = Self.pythonCaptures(in: entities, namespaces: pythonNamespaces)
        let localClasses = ScriptLocalClassIndex(entities: entities, files: files)
        var names: [Side: MemberTypeNames] = [
            .base: MemberTypeNames(snapshots: files.compactMap(\.comparison.old)),
            .target: MemberTypeNames(snapshots: files.compactMap(\.comparison.new))
        ]

        var pathReaders: [Side: [String: MemberReader]] = [:]
        for side in [Side.base, .target] {
            let owned = snapshots[side] ?? [:]
            let held = entities[side] ?? [:]
            let ordered = owned.values.sorted { $0.path < $1.path }
            let supplemental = ordered.reduce(into: [String: [MemberModuleImport]]()) { result, snapshot in
                result.merge(snapshot.scriptModuleReexports ?? [:], uniquingKeysWith: { first, _ in first })
            }
            let explicit = ordered.reduce(into: [String: [String]]()) { result, snapshot in
                result.merge(snapshot.scriptModuleExplicitExports ?? [:], uniquingKeysWith: { first, _ in first })
            }
            let localExports = ordered.reduce(into: [String: [String: String]]()) { result, snapshot in
                result.merge(snapshot.scriptModuleLocalExports ?? [:], uniquingKeysWith: { first, _ in first })
            }
            // A path that no snapshot has still reads its entities' bodies, but it imports nothing.
            for path in Set(owned.keys).union(held.keys).union(supplemental.keys).union(explicit.keys)
                .union(localExports.keys)
            {
                let namespace = pythonNamespaces[side]?[path]?.receiverNamespace
                pathReaders[side, default: [:]][path] = MemberReader(
                    entities: held[path] ?? [],
                    snapshot: owned[path],
                    typeNames: names[side] ?? MemberTypeNames(snapshots: []),
                    supplementalReexports: supplemental[path] ?? [],
                    supplementalExplicitExports: explicit[path] ?? [],
                    supplementalLocalExports: localExports[path],
                    scriptClasses: localClasses.membership[side] ?? [:],
                    pythonCaptures: captureIndices[side]?[path],
                    pythonNamespace: namespace ?? PythonReceiverNamespace()
                )
            }
        }
        pythonModuleCandidates = Self.indexPythonModulePaths(in: pathReaders)
        let modulePaths = pathReaders.mapValues(ScriptModulePaths.init)
        let resolvedPaths = Self.indexScriptAugmentations(in: pathReaders, entities: entities, paths: modulePaths)
        let declarations = Self.indexDeclarations(
            entities,
            readers: pathReaders,
            scriptPaths: resolvedPaths,
            localClasses: localClasses,
            captures: captureIndices,
            names: &names
        )
        Self.indexScriptImports(
            in: &pathReaders,
            paths: resolvedPaths,
            tables: declarations.mapValues { $0.tables(includingTests: true) }
        )
        for side in [Side.base, .target] {
            guard let sideNames = names[side] else { continue }
            for path in pathReaders[side]?.keys.map(\.self) ?? [] {
                pathReaders[side]?[path]?.typeNames = sideNames
            }
        }
        scriptModulePaths = resolvedPaths
        typeNames = names
        base = declarations[.base] ?? Declarations()
        target = declarations[.target] ?? Declarations()
        entitiesByPath = entities
        swiftProtocols = Self.protocols(in: entities)
        swiftContainers = entities.mapValues { $0.compactMapValues(SwiftMemberContainers.init) }
        readers = pathReaders
        localScriptClasses = localClasses
    }

    private static func indexPythonDeclarations(
        _ entities: [Side: [String: [SourceEntity]]], namespaces: [Side: [String: PythonPackageBindings]]
    ) -> [Side: [String: PythonDeclarations]] {
        entities.reduce(into: [:]) { result, entry in
            let (side, paths) = entry
            result[side] = paths.filter { namespaces[side]?[$0.key] != nil }.mapValues(PythonDeclarations.init)
        }
    }

    // MARK: Readers

    package func typeNames(on side: Side) -> MemberTypeNames {
        typeNames[side] ?? MemberTypeNames(snapshots: [])
    }

    /// The reader of the path on the side: of the entities at that path, whichever analyzed files' changes hold them,
    /// and of the snapshot whose path it is. Nil when no analyzed file has the path on the side.
    package func reader(forPath path: String, side: Side) -> MemberReader? {
        readers[side]?[path]
    }

    /// The entities at the path on the side, in file order, whichever analyzed files' changes hold them.
    private static func pythonCaptures(
        in entities: [Side: [String: [SourceEntity]]], namespaces: [Side: [String: PythonPackageBindings]]
    ) -> [Side: [String: PythonCaptureIndex]] {
        entities.reduce(into: [Side: [String: PythonCaptureIndex]]()) { result, entry in
            let (side, files) = entry
            for (path, declarations) in files where SourceLanguage(path: path) == .python {
                let namespace = namespaces[side]?[path]?.receiverNamespace ?? PythonReceiverNamespace()
                result[side, default: [:]][path] = PythonCaptureIndex(declarations, namespace: namespace)
            }
        }
    }

    private static func indexPythonModulePaths(in pathReaders: [Side: [String: MemberReader]])
        -> [Side: [String: Set<String>]]
    {
        pathReaders.mapValues { paths in
            paths.keys.reduce(into: [String: Set<String>]()) { result, path in
                guard path.hasSuffix(".py") else { return }
                let parts = path.split(separator: "/")
                if let name = parts.last {
                    result[String(name.dropLast(3)), default: []].insert(path)
                    if name == "__init__.py", let package = parts.dropLast().last {
                        result[String(package), default: []].insert(path)
                    }
                }
            }
        }
    }

    func entities(atPath path: String, side: Side) -> [SourceEntity] {
        entitiesByPath[side]?[path] ?? []
    }

    /// The members an entity of one side reads, with the receiver of each name after `.` or `?.` by its token's
    /// UTF-16 offset, or nil when no analyzed file of the side has the entity's path or its language is unknown.
    ///
    /// It reads the entity's whole body, so a caller that looks up many names in one entity reads it once.
    package func reads(of entity: SourceEntity, side: Side) -> MemberReads? {
        guard let language = SourceLanguage(path: entity.path) else { return nil }
        let scope = scope(of: entity, family: MemberFamily(language), side: side)
        return reader(forPath: entity.path, side: side)?
            .reads(of: entity, language: language, ownerPath: scope.typePath) { owner, member, isStatic in
                propertyReceiver(member, on: owner, isStatic: isStatic, from: scope)
            }
    }

    private static func protocols(in entities: [Side: [String: [SourceEntity]]]) -> [Side: [String: [SourceEntity]]] {
        entities.mapValues { paths in
            Dictionary(grouping: paths.values.joined().filter { $0.body.kind == "protocol_body" }, by: \.name)
        }
    }

    package func indexedTypePath(of entity: SourceEntity, side: Side) -> [String] {
        Self.indexedTypePath(
            of: entity, facts: reader(forPath: entity.path, side: side)?.scriptFacts, paths: scriptModulePaths[side]
        )
    }

    package func scope(of entity: SourceEntity, family: MemberFamily, side: Side) -> MemberScope {
        MemberScope(of: entity, family: family, side: side, typePath: indexedTypePath(of: entity, side: side))
    }

    static func indexedTypePath(
        of entity: SourceEntity, facts: ScriptModuleFacts?, paths: ScriptModulePaths? = nil
    ) -> [String] {
        let path = typePath(of: entity)
        guard !path.isEmpty else { return path }
        let raw = facts?.ambientModule(at: entity.range.start.utf16Offset).map { [ambientModuleComponent($0)] + path }
            ?? path
        return paths?.canonicalTypePath(raw, in: entity.path) ?? raw
    }

    static func ambientModuleComponent(_ module: String) -> String {
        "\"\(module)\""
    }

    func pythonCapturedBindings(of entity: SourceEntity, side: Side) -> PythonCapturedBindings {
        reader(forPath: entity.path, side: side)?.pythonCapturedBindings(of: entity) ?? PythonCapturedBindings()
    }

    func propertyTables(for scope: MemberScope) -> MemberDeclarationTables {
        declarations(scope.side).tables(includingTests: scope.isTest)
    }

    /// The modules and packages that the side of the file with the path imports, by the names its code uses for
    /// them: a Go package's alias or last path component, a Python module's alias or first component, a script
    /// import's local names, or a Swift module's name. Empty when no analyzed snapshot of the side has the path.
    package func imports(ofPath path: String, side: Side) -> Set<String> {
        reader(forPath: path, side: side)?.imports ?? []
    }

    // MARK: Declarations

    /// The last names of the types of the family that declare a member of the name on the side. Without
    /// `includingTests`, only the declarations outside test paths (`SourcePathRole.isTest`) count, as for a reader
    /// outside test paths. Types that share a last name count once; `typePaths(declaring:family:side:includingTests:)`
    /// tells them apart.
    package func containers(
        declaring member: String,
        family: MemberFamily,
        side: Side,
        includingTests: Bool = true
    ) -> Set<String> {
        Set(typePaths(declaring: member, family: family, side: side, includingTests: includingTests).compactMap(\.last))
    }

    /// The last names of the types of the family that declare a member of the name on either side. Without
    /// `includingTests`, only the declarations outside test paths count.
    package func containers(
        declaring member: String,
        family: MemberFamily,
        includingTests: Bool = true
    ) -> Set<String> {
        Set(typePaths(declaring: member, family: family, includingTests: includingTests).compactMap(\.last))
    }

    /// The full paths of the types of the family that declare a member of the name on the side.
    package func typePaths(
        declaring member: String,
        family: MemberFamily,
        side: Side,
        includingTests: Bool = true
    ) -> Set<[String]> {
        declarations(side).tables(includingTests: includingTests).members[family]?[member] ?? []
    }

    /// The full paths of the types of the family that declare a member of the name on either side.
    package func typePaths(
        declaring member: String,
        family: MemberFamily,
        includingTests: Bool = true
    ) -> Set<[String]> {
        typePaths(declaring: member, family: family, side: .base, includingTests: includingTests)
            .union(typePaths(declaring: member, family: family, side: .target, includingTests: includingTests))
    }

    /// Go promotes a member from the shallowest embedded type that declares it, provided its path is unique.
    package func goMemberOwner(_ member: String, receiver: [String], scope: MemberScope) -> [String]? {
        guard let root = receiver.last else { return nil }
        let names = typeNames(on: scope.side)
        guard let unit = names.goPackage(of: scope.path),
              let declaring = declarations(scope.side).tables(includingTests: scope.isTest).goMembers[unit]?[member]
        else { return nil }
        var level = [root: 1]
        var visited = Set<String>()
        while !level.isEmpty {
            let matches = level.filter { declaring.contains([$0.key]) }
            if !matches.isEmpty {
                guard matches.count == 1, let match = matches.first, match.value == 1 else { return nil }
                return [match.key]
            }
            visited.formUnion(level.keys)
            var next: [String: Int] = [:]
            for (owner, count) in level {
                for embedded in names.goEmbeddedTypes(of: owner, in: unit) where !visited.contains(embedded) {
                    next[embedded] = min(2, next[embedded, default: 0] + count)
                }
            }
            level = next
        }
        return nil
    }

    /// Whether a member's name is one that standard collections, strings, results, loggers and views share, so that
    /// a read or a call through an untyped receiver says nothing about the type: one of
    /// `MemberReferences.commonNames`, compared case-insensitively.
    package static func isCommon(_ member: String) -> Bool {
        MemberReferences.commonNames.contains(member.lowercased())
    }

    /// The full path of the only type that declares the member on either side, when only the side a use reads
    /// declares it: a member new by name for a read that starts, or gone by name for one that stops. A reader outside
    /// test paths counts only the declarations outside them.
    func soleType(of member: String, isGone: Bool, in scope: MemberScope) -> [String]? {
        let before = typePaths(declaring: member, family: scope.family, side: .base, includingTests: scope.isTest)
        let after = typePaths(declaring: member, family: scope.family, side: .target, includingTests: scope.isTest)
        let (present, absent) = isGone ? (before, after) : (after, before)
        guard absent.isEmpty, present.count == 1 else { return nil }
        return present.first
    }

    // MARK: Types

    /// Whether the method is declared in the body of a protocol of its own type path, in its own file.
    package func isSwiftProtocolRequirement(_ entity: SourceEntity, side: Side) -> Bool {
        swiftContainers[side]?[entity.path]?.isRequirement(entity) == true
    }

    /// Whether the method is declared in the body of an extension of its own type path, in its own file.
    package func isSwiftExtensionMember(_ entity: SourceEntity, side: Side) -> Bool {
        swiftContainers[side]?[entity.path]?.isExtensionMember(entity) == true
    }

    /// The full path of the type an entity is or is declared in, outermost name first, with dotted names such as an
    /// `extension Outer.Inner`'s split into their parts; empty for an entity in no type. It is the same for a type,
    /// its extensions and their members: `["Outer", "Inner"]`.
    package static func typePath(of entity: SourceEntity) -> [String] {
        if SourceLanguage(path: entity.path) == .rust {
            let module = RustModules.module(of: entity)
            if entity.kind == .type || entity.kind == .typeExtension {
                return module + [RustModules.identifier(entity.name)]
            }
            guard let owner = entity.resolvedContainerPath.last else { return [] }
            return rustTypePath(owner, in: module)
        }
        let outer = entity.resolvedContainerPath.flatMap { $0.split(separator: ".").map(String.init) }
        guard entity.kind == .type || entity.kind == .typeExtension else { return outer }
        return outer + entity.name.split(separator: ".").map(String.init)
    }

    /// The full path of the type that a type name, such as `State` or `Outer.Inner`, means where the scope is: the
    /// first type of the name nested in the scope's type or in a type around it, from the innermost out, then a
    /// top-level type of the name, and otherwise the only type the analyzed files of the scope's side and family
    /// declare by that name. Nil when they declare none or several. A reader outside test paths ignores the types
    /// that only test paths declare.
    package func resolve(type name: String, in scope: MemberScope) -> [String]? {
        if scope.family == .rust {
            return resolveRustType(name, in: scope)
        }
        // A script or Python file can import a type under another name.
        if scope.family == .script, let reader = reader(forPath: scope.path, side: scope.side),
           reader.importedScriptTypes[name] != nil || reader.scriptTypeImports.contains(where: {
               Self.scriptNames(from: $0, written: name, reader: reader) != nil
           })
        {
            let found = scriptTypeOrigins(named: name, from: scope, reader: reader)
            let types = Set(found.filter { $0.path != scope.path }.map(\.typePath))
            return types.count == 1 ? types.first : nil
        }
        let reader = reader(forPath: scope.path, side: scope.side)
        let written = if scope.family == .python, let reader,
                         let prefix = reader.moduleImports.flatMap(\.namespaces)
                         .filter({ name.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count })
        {
            String(name.dropFirst(prefix.count + 1))
        } else if scope.family == .script || scope.family == .python {
            reader?.importedName(of: name) ?? name
        } else {
            name
        }
        let parts = written.split(separator: ".").map(String.init)
        guard let last = parts.last else { return nil }
        let known = declarations(scope.side).tables(includingTests: scope.isTest).types[scope.family]?[last] ?? []
        for depth in stride(from: scope.typePath.count, through: 0, by: -1) {
            if depth == 0, scope.family == .script,
               let sibling = scriptModulePaths[scope.side]?.siblingTypePath(parts, in: scope), known.contains(sibling)
            {
                return sibling
            }
            let path = Array(scope.typePath.prefix(depth)) + parts
            let canonical = scope.family == .script
                ? scriptModulePaths[scope.side]?.canonicalTypePath(path, in: scope.path) ?? path
                : path
            if known.contains(canonical) {
                return canonical
            }
        }
        let named = known.filter { $0.count >= parts.count && Array($0.suffix(parts.count)) == parts }
        return named.count == 1 ? named.first : nil
    }

    private func resolveRustType(_ name: String, in scope: MemberScope) -> [String]? {
        let module = RustModules.module(ofPath: scope.path) + scope.rustInlineModule
        let imports = reader(forPath: scope.path, side: scope.side)?.rustFacts?.imports.filter {
            $0.module == scope.rustInlineModule && ($0.scope?.contains(scope.rustOffset ?? -1) ?? true)
        } ?? []
        var qualified = RustModules.pathSegments(name)
        var visited: Set<String> = []
        while let head = qualified.first,
              let binding = imports.filter({ $0.local == RustModules.typeStem(head) }).min(by: {
                  ($0.scope?.count ?? Int.max) < ($1.scope?.count ?? Int.max)
              }), binding.path != [head]
        {
            guard visited.insert(head).inserted, let tail = binding.path.last else { return nil }
            let generic = String(head.dropFirst(RustModules.typeStem(head).count))
            qualified = binding.path.dropLast() + [tail + generic] + qualified.dropFirst()
        }
        let canonical = Self.rustTypePath(qualified.joined(separator: "::"), in: module)
        guard let spelling = canonical.last else { return nil }
        let stem = RustModules.typeStem(spelling)
        let known = declarations(scope.side).tables(includingTests: scope.isTest).types[.rust]?[stem] ?? []
        if known.contains(canonical) || known.contains(canonical.dropLast() + [stem]) {
            return canonical
        }
        guard qualified.count == 1, known.count == 1, let match = known.first else { return nil }
        return match.dropLast() + [spelling]
    }

    private static func rustTypePath(_ spelling: String, in module: [String]) -> [String] {
        let segments = RustModules.pathSegments(spelling)
        switch segments.first {
        case "crate": return Array(segments.dropFirst())
        case "self": return module + segments.dropFirst()
        case "super":
            let levels = segments.prefix { $0 == "super" }.count
            return Array(module.dropLast(levels)) + segments.dropFirst(levels)
        default: return module + segments
        }
    }

    /// Whether the scope can name the type at the path as the one that the file at `path` declares or extends, when it
    /// names it `name` (nil for a read that names no type, such as one through a variable that only one type's members
    /// fit).
    ///
    /// - Swift: a member that another SwiftPM module (`swiftModule(ofPath:)`) declares, in a type's body or in an
    ///   extension, only when the reader's file imports that module (`import B` or `@testable import B`). A type
    ///   that several modules declare is the reader's module's own, if it declares one, or else the one of the only
    ///   such module the reader's file imports; an extension extends the type that its own file sees by that rule. A
    ///   path outside that layout sees every type, and a file sees its own module's.
    /// - TypeScript, JavaScript and Python: a type in another file only through an import of that file's module that
    ///   names it, as `name` when given (`{ Props }`, `{ Props as P }` for `P`, Python's `from m import Props` or `*`),
    ///   or through a namespace or default import, or Python's `import m`, that the file qualifies it with
    ///   (`Util.Props`); never when the reader's own file declares a type of that path.
    /// - Go: only a type in the reader's own package.
    ///
    /// A reader outside test paths ignores the declarations in test paths.
    package func canSee(type typePath: [String], in path: String, from scope: MemberScope, named name: String? = nil)
        -> Bool
    {
        switch scope.family {
        case .swift: canSeeSwiftType(typePath, in: path, from: scope)
        case .go:
            canSeeGoDeclaration(in: path, from: scope)
        case .script: canSeeScriptType(typePath, in: path, from: scope, named: name)
        case .python: canSeeImportedType(typePath, in: path, from: scope, named: name)
        case .rust: canSeeRustDeclaration(in: path, from: scope)
        }
    }

    /// Whether a Rust declaration in `path` is in the reader's own crate, which can name it by a path or a `use`.
    /// Visibility (`pub`) is not modelled. A reader outside test paths ignores declarations in test paths.
    package func canSeeRustDeclaration(in path: String, from scope: MemberScope) -> Bool {
        guard scope.isTest || !SourcePathRole.isTest(path) else { return false }
        guard let modules = rustModules[scope.side] else {
            return Self.rustCrate(ofPath: path) == Self.rustCrate(ofPath: scope.path)
        }
        let crates = Set(modules.modules(at: scope.path).map(\.crate))
        return modules.modules(at: path).contains { crates.contains($0.crate) }
    }

    package static func rustCrate(ofPath path: String) -> String {
        RustModules.crate(ofPath: path)
    }

    package func canSeeGoDeclaration(in path: String, from scope: MemberScope) -> Bool {
        let names = typeNames(on: scope.side)
        guard let unit = names.goPackage(of: scope.path) else { return false }
        return names.goPackage(of: path) == unit && (scope.isTest || !SourcePathRole.isTest(path))
    }

    /// The SwiftPM module of a Swift file: the directory after the first `Sources` or `Tests` directory of its path,
    /// such as `App` for `Sources/App/Views/Frame.swift`, or nil for a path laid out otherwise. Call resolution reads
    /// a path's module alike.
    package static func swiftModule(ofPath path: String) -> String? {
        swiftUnit(ofPath: path).flatMap { $0.split(separator: "/").last.map(String.init) }
    }

    private func canSeeSwiftType(_ typePath: [String], in path: String, from scope: MemberScope) -> Bool {
        guard let own = Self.swiftUnit(ofPath: scope.path), let unit = Self.swiftUnit(ofPath: path) else { return true }
        // A member that another module declares, in the type's body or an extension, needs that module's import.
        if unit != own, !imports(ofPath: scope.path, side: scope.side).contains(Self.moduleName(ofUnit: unit)) {
            return false
        }
        let declaring = units(declaring: typePath, in: scope)
        guard declaring.count > 1 else { return true }
        let seen = swiftUnit(among: declaring, seenFrom: own, at: scope.path, side: scope.side)
        return seen != nil && seen == swiftUnit(among: declaring, seenFrom: unit, at: path, side: scope.side)
    }

    /// The name of the module whose directory is `unit`: `App` for `Sources/App`.
    private static func moduleName(ofUnit unit: String) -> String {
        String(unit.split(separator: "/").last ?? "")
    }

    /// Which of the modules that declare a type a file in the module `unit` means by the type's name: its own, or else
    /// the only one that the file imports.
    private func swiftUnit(among declaring: Set<String>, seenFrom unit: String, at path: String, side: Side)
        -> String?
    {
        if declaring.contains(unit) {
            return unit
        }
        let imported = declaring.filter { imports(ofPath: path, side: side).contains(Self.moduleName(ofUnit: $0)) }
        return imported.count == 1 ? imported.first : nil
    }

    private func canSeeImportedType(_ typePath: [String], in path: String, from scope: MemberScope, named name: String?)
        -> Bool
    {
        guard path != scope.path else { return true }
        guard let exported = typePath.first, !units(declaring: typePath, in: scope).contains(scope.path),
              let importer = reader(forPath: scope.path, side: scope.side)
        else { return false }
        // A file reaches a nested type through its outermost type, which is what it imports.
        let local = typePath.count == 1 ? name : nil
        return importer.moduleImports.contains { statement in
            guard MemberImports.module(statement.module, importedBy: scope.path, is: path, family: scope.family)
            else { return false }
            if let local, statement.namespaces.contains(where: { local == $0 + "." + exported }) {
                return true
            }
            return statement.isNaming(exported, as: local, qualified: importer.qualifiedNames)
        }
    }

    func units(declaring typePath: [String], in scope: MemberScope) -> Set<String> {
        declarations(scope.side).tables(includingTests: scope.isTest).units[scope.family]?[typePath] ?? []
    }

    private func declarations(_ side: Side) -> Declarations {
        side == .base ? base : target
    }
}

/// What some of one side's files declare, by family.
struct MemberDeclarationTables {
    /// The full paths of the types that declare each member, by member name.
    var members: [MemberFamily: [String: Set<[String]>]] = [:]
    var goMembers: [GoPackage: [String: Set<[String]>]] = [:]
    /// The full paths of the types, by last name.
    var types: [MemberFamily: [String: Set<[String]>]] = [:]
    /// The units that declare each type, by full path: Swift modules' directories, files, and Go package directories.
    var units: [MemberFamily: [[String]: Set<String>]] = [:]
    var definitionScopes: [MemberFamily: [[String]: Set<MemberScope>]] = [:]
    var scriptLocalProperties: [ScriptLocalClassID: [String: Set<MemberIndex.LocatedProperty>]] = [:]
    var properties: [MemberFamily: [[String]: [String: Set<MemberIndex.LocatedProperty>]]] = [:]
}

/// Where a reader is, which decides what a type name in it can mean (`MemberIndex.resolve(type:in:)`) and which
/// files' types it can name (`MemberIndex.canSee(type:in:from:named:)`).
package struct MemberScope: Hashable, Sendable {
    /// The reader's file.
    package let path: String
    /// The full path of the type the reader is or is in (`MemberIndex.typePath(of:)`); empty outside any type.
    package let typePath: [String]
    package let family: MemberFamily
    /// The side the reader is read from.
    package let side: MemberIndex.Side
    /// Whether the reader is in a test path (`SourcePathRole.isTest`), so that it sees test declarations too.
    package let isTest: Bool
    let rustInlineModule: [String]
    private(set) var rustOffset: Int?

    package init(path: String, family: MemberFamily, side: MemberIndex.Side, typePath: [String] = []) {
        self.path = path
        self.typePath = typePath
        self.family = family
        self.side = side
        isTest = SourcePathRole.isTest(path)
        rustInlineModule = []
        rustOffset = nil
    }

    package init(of entity: SourceEntity, family: MemberFamily, side: MemberIndex.Side, typePath: [String]? = nil) {
        path = entity.path
        self.typePath = typePath ?? MemberIndex.typePath(of: entity)
        self.family = family
        self.side = side
        isTest = SourcePathRole.isTest(entity.path)
        rustInlineModule = family == .rust ? RustModules.inlineModules(of: entity) : []
        rustOffset = family == .rust ? entity.range.start.utf16Offset : nil
    }

    package func atRustOffset(_ offset: Int) -> Self {
        guard family == .rust else { return self }
        var result = self
        result.rustOffset = offset
        return result
    }
}
