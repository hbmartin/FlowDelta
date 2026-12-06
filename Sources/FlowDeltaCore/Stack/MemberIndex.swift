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
    private let readers: [Side: [String: MemberReader]]
    let localScriptClasses: ScriptLocalClassIndex

    struct LocatedProperty: Hashable, Sendable {
        let scope: MemberScope
        let type: MemberPropertyType
    }

    /// What one side declares, by family: all of it, and what test paths do not declare.
    private struct Declarations {
        private var all = MemberDeclarationTables()
        private var production = MemberDeclarationTables()

        func tables(includingTests: Bool) -> MemberDeclarationTables {
            includingTests ? all : production
        }

        /// Records a type path, and the unit that declares it, if any.
        mutating func insert(type path: [String], unit: String?, family: MemberFamily, isTest: Bool) {
            guard let last = path.last else { return }
            all.types[family, default: [:]][last, default: []].insert(path)
            if let unit {
                all.units[family, default: [:]][path, default: []].insert(unit)
            }
            if !isTest {
                production.types[family, default: [:]][last, default: []].insert(path)
                if let unit {
                    production.units[family, default: [:]][path, default: []].insert(unit)
                }
            }
        }

        mutating func insert(
            member: String,
            of type: [String],
            family: MemberFamily,
            goPackage: GoPackage?,
            isTest: Bool
        ) {
            all.members[family, default: [:]][member, default: []].insert(type)
            if let goPackage {
                all.goMembers[goPackage, default: [:]][member, default: []].insert(type)
            }
            if !isTest {
                production.members[family, default: [:]][member, default: []].insert(type)
                if let goPackage {
                    production.goMembers[goPackage, default: [:]][member, default: []].insert(type)
                }
            }
        }

        mutating func insert(definition scope: MemberScope) {
            all.definitionScopes[scope.family, default: [:]][scope.typePath, default: []].insert(scope)
            if !scope.isTest {
                production.definitionScopes[scope.family, default: [:]][scope.typePath, default: []].insert(scope)
            }
        }

        mutating func insert(property name: String, types: Set<MemberPropertyType>, scope: MemberScope) {
            guard !types.isEmpty else { return }
            let located = types.map { LocatedProperty(scope: scope, type: $0) }
            all.properties[scope.family, default: [:]][scope.typePath, default: [:]][name, default: []]
                .formUnion(located)
            if !scope.isTest {
                production.properties[scope.family, default: [:]][scope.typePath, default: [:]][name, default: []]
                    .formUnion(located)
            }
        }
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
        let localClasses = ScriptLocalClassIndex(entities: entities, files: files)
        var baseNames = MemberTypeNames(snapshots: files.compactMap(\.comparison.old))
        var targetNames = MemberTypeNames(snapshots: files.compactMap(\.comparison.new))
        var declaredBase = Declarations()
        var declaredTarget = Declarations()
        for file in files {
            Self.declare(
                file.entityChanges.compactMap(\.old),
                side: .base,
                localScriptClasses: localClasses.membership[.base] ?? [:],
                into: &declaredBase,
                typeNames: &baseNames
            )
            Self.declare(
                file.entityChanges.compactMap(\.new),
                side: .target,
                localScriptClasses: localClasses.membership[.target] ?? [:],
                into: &declaredTarget,
                typeNames: &targetNames
            )
        }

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
                pathReaders[side, default: [:]][path] = MemberReader(
                    entities: held[path] ?? [],
                    snapshot: owned[path],
                    typeNames: side == .base ? baseNames : targetNames,
                    supplementalReexports: supplemental[path] ?? [],
                    supplementalExplicitExports: explicit[path] ?? [],
                    supplementalLocalExports: localExports[path],
                    scriptClasses: localClasses.membership[side] ?? [:]
                )
            }
        }
        typeNames = [.base: baseNames, .target: targetNames]
        base = declaredBase
        target = declaredTarget
        entitiesByPath = entities
        readers = pathReaders
        localScriptClasses = localClasses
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
    func entities(atPath path: String, side: Side) -> [SourceEntity] {
        entitiesByPath[side]?[path] ?? []
    }

    /// The members an entity of one side reads, with the receiver of each name after `.` or `?.` by its token's
    /// UTF-16 offset, or nil when no analyzed file of the side has the entity's path or its language is unknown.
    ///
    /// It reads the entity's whole body, so a caller that looks up many names in one entity reads it once.
    package func reads(of entity: SourceEntity, side: Side) -> MemberReads? {
        guard let language = SourceLanguage(path: entity.path) else { return nil }
        let scope = MemberScope(of: entity, family: MemberFamily(language), side: side)
        return reader(forPath: entity.path, side: side)?
            .reads(of: entity, language: language) { owner, member, isStatic in
                propertyReceiver(member, on: owner, isStatic: isStatic, from: scope)
            }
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

    /// The full path of the type an entity is or is declared in, outermost name first, with dotted names such as an
    /// `extension Outer.Inner`'s split into their parts; empty for an entity in no type. It is the same for a type,
    /// its extensions and their members: `["Outer", "Inner"]`.
    package static func typePath(of entity: SourceEntity) -> [String] {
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
        // A script or Python file can import a type under another name.
        if scope.family == .script, let reader = reader(forPath: scope.path, side: scope.side),
           reader.moduleImports.contains(where: { scriptNames(from: $0, written: name, reader: reader) != nil })
        {
            let paths = Set(declarations(scope.side).tables(includingTests: scope.isTest).types[.script, default: [:]]
                .values.flatMap(\.self)).filter { typePath in
                units(declaring: typePath, in: scope).contains { path in
                    path != scope.path && canSeeScriptType(typePath, in: path, from: scope, named: name)
                }
            }
            return paths.count == 1 ? paths.first : nil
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
            let path = Array(scope.typePath.prefix(depth)) + parts
            if known.contains(path) {
                return path
            }
        }
        let named = known.filter { $0.count >= parts.count && Array($0.suffix(parts.count)) == parts }
        return named.count == 1 ? named.first : nil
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
        }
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

    private func canSeeScriptType(_ typePath: [String], in path: String, from scope: MemberScope, named name: String?)
        -> Bool
    {
        guard path != scope.path else { return true }
        let declaring = units(declaring: typePath, in: scope)
        guard let exported = typePath.first, !declaring.contains(scope.path) else {
            return false
        }
        let readers = readers[scope.side] ?? [:]
        if let definer = readers[path], definer.isAmbientScript || definer.scriptGlobalTypes.contains(typePath) {
            return name == nil || name == exported
        }
        guard let entry = readers[scope.path] else { return false }
        struct Search: Hashable {
            let path: String
            let names: [String]
        }
        func sources(of specifier: String, from importer: String, exporting names: [String]) -> [Search] {
            // Resolve paths against the current revision, including index files and module aliases.
            readers.keys.filter { MemberImports.module(specifier, importedBy: importer, is: $0, family: .script) }
                .map { Search(path: $0, names: names) }
        }
        var pending = entry.moduleImports.flatMap { statement in
            (scriptNames(from: statement, written: name, reader: entry) ?? []).flatMap {
                sources(of: statement.module, from: scope.path, exporting: $0)
            }
        }
        var visited: Set<Search> = []
        var definingPaths: Set<String> = []
        while let candidate = pending.popLast() {
            guard visited.insert(candidate).inserted, let reader = readers[candidate.path],
                  let first = candidate.names.first
            else { continue }
            let rest = Array(candidate.names.dropFirst())
            let exports = reader.scriptExport(named: first, followedBy: rest)
            if declaring.contains(candidate.path), let local = exports.local,
               [local] + rest == typePath || rest.isEmpty && local == exported
            {
                definingPaths.insert(candidate.path)
            }
            for reexport in exports.reexports {
                pending += sources(of: reexport.module, from: candidate.path, exporting: reexport.names)
            }
        }
        return definingPaths == [path]
    }

    private func scriptNames(
        from statement: MemberModuleImport, written: String?, reader: MemberReader
    ) -> Set<[String]>? {
        if let written {
            let parts = written.split(separator: ".").map(String.init)
            guard let first = parts.first else { return nil }
            if let name = statement.names[first] {
                return [[name] + parts.dropFirst()]
            }
            if parts.count > 1, statement.namespaces.contains(first) {
                return [Array(parts.dropFirst())]
            }
            return nil
        }
        let qualified = statement.namespaces.flatMap { reader.qualifiedNames[$0] ?? [] }
        let names = Set(statement.names.values.map { [$0] }).union(qualified.map { [$0] })
        return names.isEmpty ? nil : names
    }

    /// The units that declare the type on the scope's side: Swift modules' directories, TypeScript, JavaScript and
    /// Python files, and Go package directories.
    private func units(declaring typePath: [String], in scope: MemberScope) -> Set<String> {
        declarations(scope.side).tables(includingTests: scope.isTest).units[scope.family]?[typePath] ?? []
    }

    /// The unit that a type declared in the file belongs to, or nil for a Swift file outside the SwiftPM layout.
    private static func unit(of path: String, family: MemberFamily) -> String? {
        switch family {
        case .swift: swiftUnit(ofPath: path)
        case .go: directory(of: path)
        case .script, .python: path
        }
    }

    /// The directory of a Swift file's SwiftPM module, such as `Sources/App`, or nil for a path laid out otherwise.
    static func swiftUnit(ofPath path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let root = parts.firstIndex(where: { $0 == "Sources" || $0 == "Tests" }), root + 2 < parts.count
        else { return nil }
        return parts[...(root + 1)].joined(separator: "/")
    }

    private static func directory(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    private func declarations(_ side: Side) -> Declarations {
        side == .base ? base : target
    }

    private static func declare(
        _ entities: [SourceEntity],
        side: Side,
        localScriptClasses: [StableID: ScriptLocalClassID],
        into declared: inout Declarations,
        typeNames: inout MemberTypeNames
    ) {
        var isTestPath: [String: Bool] = [:]
        for entity in entities {
            guard localScriptClasses[entity.id] == nil, let language = SourceLanguage(path: entity.path) else {
                continue
            }
            let family = MemberFamily(language)
            let isTest = isTestPath[entity.path] ?? SourcePathRole.isTest(entity.path)
            isTestPath[entity.path] = isTest
            if language == .go, entity.kind == .topLevelBinding, !isTest {
                typeNames.insert(goBinding: entity)
            }
            if let type = MemberDeclarations.ownType(of: entity) {
                typeNames.insert(type, family: family)
                if language == .go {
                    typeNames.insertGoEmbeddings(of: entity)
                }
            }
            if language == .go, entity.kind == .function {
                typeNames.insertGoResults(of: entity, isTest: isTest)
            }
            if let result = MemberDeclarations.resultType(of: entity, language: language) {
                typeNames.insert(result: result, of: entity.name, family: family)
            }
            let typePath = Self.typePath(of: entity)
            guard !typePath.isEmpty else { continue }
            // Only a type's declaration, not an extension or a member, says which unit declares it.
            let unit = entity.kind == .type ? Self.unit(of: entity.path, family: family) : nil
            declared.insert(type: typePath, unit: unit, family: family, isTest: isTest)
            let scope = MemberScope(of: entity, family: family, side: side)
            if entity.kind == .type {
                declared.insert(definition: scope)
            }
            guard !MemberDeclarations.isLocal(entity, in: entities) else { continue }
            let members = MemberDeclarations.declarations(in: entity, language: language, entities: entities)
            Self.recordMembers(members, of: entity, scope: scope, typeNames: typeNames, into: &declared)
        }
    }

    private static func recordMembers(
        _ members: [String: MemberDeclaration],
        of entity: SourceEntity,
        scope: MemberScope,
        typeNames: MemberTypeNames,
        into declared: inout Declarations
    ) {
        var names = Set(members.keys)
        for (name, declaration) in members {
            declared.insert(property: name, types: declaration.receiverTypes, scope: scope)
        }
        if let method = MemberDeclarations.methodName(of: entity) {
            names.insert(method)
        }
        let goPackage = scope.family == .go ? typeNames.goPackage(of: entity.path) : nil
        for name in names {
            declared.insert(
                member: name,
                of: scope.typePath,
                family: scope.family,
                goPackage: goPackage,
                isTest: scope.isTest
            )
        }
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

    package init(of entity: SourceEntity, family: MemberFamily, side: MemberIndex.Side) {
        path = entity.path
        typePath = MemberIndex.typePath(of: entity)
        self.family = family
        self.side = side
        isTest = SourcePathRole.isTest(entity.path)
    }
}
