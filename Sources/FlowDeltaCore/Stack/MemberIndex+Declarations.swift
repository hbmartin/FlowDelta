extension MemberIndex {
    /// What one side declares, by family: all of it, and what test paths do not declare.
    struct Declarations {
        private var all = MemberDeclarationTables()
        private var production = MemberDeclarationTables()

        func tables(includingTests: Bool) -> MemberDeclarationTables {
            includingTests ? all : production
        }

        mutating func insert(
            local: ScriptLocalClassID,
            property: String,
            types: Set<MemberPropertyType>,
            scope: MemberScope
        ) {
            guard !types.isEmpty else { return }
            let located = types.map { LocatedProperty(scope: scope, type: $0) }
            all.scriptLocalProperties[local, default: [:]][property, default: []].formUnion(located)
            if !scope.isTest {
                production.scriptLocalProperties[local, default: [:]][property, default: []].formUnion(located)
            }
        }

        /// Records a type path, and the unit that declares it, if any.
        mutating func insert(type path: [String], unit: String?, family: MemberFamily, isTest: Bool) {
            guard let last = path.last else { return }
            all.types[family, default: [:]][last, default: []].insert(path)
            if let unit {
                all.units[family, default: [:]][path, default: []].insert(ExactPath(unit))
            }
            if !isTest {
                production.types[family, default: [:]][last, default: []].insert(path)
                if let unit {
                    production.units[family, default: [:]][path, default: []].insert(ExactPath(unit))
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

    /// The unit that a type declared in the file belongs to, or nil for a Swift file outside the SwiftPM layout.
    private static func unit(of path: String, family: MemberFamily) -> String? {
        switch family {
        case .swift: swiftUnit(ofPath: path)
        case .go: directory(of: path)
        case .rust: rustCrate(ofPath: path)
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

    static func indexDeclarations(
        _ entities: [Side: [ExactPath: [SourceEntity]]],
        readers: [Side: [ExactPath: MemberReader]],
        scriptPaths: [Side: ScriptModulePaths],
        localClasses: ScriptLocalClassIndex,
        captures: [Side: [ExactPath: PythonCaptureIndex]],
        names: inout [Side: MemberTypeNames]
    ) -> [Side: Declarations] {
        var result: [Side: Declarations] = [:]
        for (side, groups) in entities {
            guard var sideNames = names[side] else { continue }
            var declared = Declarations()
            for (path, group) in groups {
                declare(
                    group,
                    side: side,
                    localScriptClasses: localClasses.membership[side] ?? [:],
                    pythonCaptures: captures[side]?[path],
                    file: (readers[side]?[path], scriptPaths[side]),
                    into: &declared,
                    typeNames: &sideNames
                )
            }
            names[side] = sideNames
            result[side] = declared
        }
        return result
    }

    private static func declare(
        _ entities: [SourceEntity],
        side: Side,
        localScriptClasses: [StableID: ScriptLocalClassID],
        pythonCaptures: PythonCaptureIndex?,
        file: (reader: MemberReader?, scriptPaths: ScriptModulePaths?),
        into declared: inout Declarations,
        typeNames: inout MemberTypeNames
    ) {
        let enclosed = pythonCaptures?.enclosed ?? []
        var isTestPath: [String: Bool] = [:]
        for entity in entities {
            guard let language = SourceLanguage(path: entity.path) else { continue }
            if let local = localScriptClasses[entity.id] {
                let scope = MemberScope(of: entity, family: .script, side: side)
                let members = MemberDeclarations.declarations(in: entity, language: language, entities: entities)
                for (name, declaration) in members {
                    declared.insert(local: local, property: name, types: declaration.receiverTypes, scope: scope)
                }
                continue
            }
            let family = MemberFamily(language)
            let isTest = isTestPath[entity.path] ?? typeNames.isTest(entity.path, family: family)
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
            let typePath = indexedTypePath(
                of: entity,
                facts: file.reader?.scriptFacts,
                paths: file.scriptPaths,
                rustFacts: file.reader?.rustFacts,
                rustModule: typeNames.rustModule(of: entity),
                rustAbsoluteAtRoot: typeNames.rustIndex?.startsAbsolutePathsAtRoot(of: entity) == true
            )
            let scope = MemberScope(of: entity, family: family, side: side, typePath: typePath, isTest: isTest)
            typeNames.recordResult(of: entity, language: language, scope: scope, enclosed: enclosed.contains(entity.id))
            guard !typePath.isEmpty else { continue }
            // Only a type's declaration, not an extension or a member, says which unit declares it.
            let definesType = entity.kind == .type
                && !(file.reader?.scriptFacts?.isModule == true
                    && file.reader?.scriptFacts?.ambientModule(at: entity.range.start.utf16Offset) != nil)
            let unit = definesType ? Self.unit(of: entity.path, family: family) : nil
            declared.insert(type: typePath, unit: unit, family: family, isTest: isTest)
            let mergesType = entity.kind == .type
                && file.scriptPaths?.mergedPaths[typePath[0]]?.contains(ExactPath(entity.path)) == true
            if definesType || mergesType {
                declared.insert(definition: scope)
            }
            guard !MemberDeclarations.isLocal(entity, in: entities) else { continue }
            let members = MemberDeclarations.declarations(
                in: entity,
                language: language,
                entities: entities,
                pythonCaptured: pythonCaptures?.bindings(for: entity) ?? PythonCapturedBindings(),
                pythonNamespace: file.reader?.pythonNamespace(for: entity) ?? PythonReceiverNamespace()
            )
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
