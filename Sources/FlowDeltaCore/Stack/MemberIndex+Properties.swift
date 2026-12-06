extension MemberIndex {
    func propertyReceiver(
        _ member: String, on owner: MemberReceiver, isStatic: Bool, from scope: MemberScope
    ) -> MemberReceiver? {
        let tables = propertyTables(for: scope)
        if case let .scriptLocalClass(local, _) = owner {
            let properties = tables.scriptLocalProperties[local]?[member] ?? []
            return commonPropertyReceiver(
                properties.filter { $0.type.isStatic == isStatic },
                tables: tables,
                scope: scope
            )
        }
        let root: [String]
        let written: String?
        let exact: MemberScope?
        switch owner {
        case let .type(name), let .scriptType(name, _):
            guard let path = resolve(type: name, in: scope) else { return nil }
            (root, written, exact) = (path, name, nil)
        case let .owner(path):
            (root, written, exact) = (path, nil, nil)
        case let .propertyType(declaration), let .scriptImportedType(declaration, _):
            (root, written, exact) = (declaration.typePath, nil, declaration)
        case let .pythonImportedType(imported):
            guard let declaration = pythonImportedScope(imported, from: scope) else { return nil }
            (root, written, exact) = (declaration.typePath, nil, declaration)
        default:
            return nil
        }
        let path = scope.family == .go ? goMemberOwner(member, receiver: root, scope: exact ?? scope) ?? root : root
        let visible = tables.properties[scope.family]?[path]?[member, default: []].filter { property in
            guard property.type.isStatic == isStatic || scope.family == .python && !isStatic else { return false }
            if let exact {
                return sameUnit(path: property.scope.path, as: exact)
            }
            return canSee(type: path, in: property.scope.path, from: scope, named: written)
        } ?? []
        let candidates = scope.family == .python ? Self.pythonProperties(visible, isStatic: isStatic) : visible
        return commonPropertyReceiver(candidates, tables: tables, scope: scope)
    }

    private static func pythonProperties(_ visible: [LocatedProperty], isStatic: Bool) -> [LocatedProperty] {
        if isStatic {
            return visible.filter { !$0.type.pythonAnnotationOnly }
        }
        let instance = visible.filter { !$0.type.isStatic }
        if instance.isEmpty {
            return visible
        }
        if instance.contains(where: \.type.hasReceiver) {
            return instance
        }
        let annotations = visible.filter(\.type.pythonInstanceAnnotation)
        return annotations.isEmpty ? instance : annotations
    }

    private func commonPropertyReceiver(
        _ visible: [LocatedProperty], tables: MemberDeclarationTables, scope: MemberScope
    ) -> MemberReceiver? {
        let stated = visible.filter(\.type.isExplicit)
        let candidates: [LocatedProperty] = if scope.family == .python, !stated.isEmpty {
            visible.filter { $0.type.isExplicit || !$0.type.isStatic && $0.type.hasReceiver }
        } else {
            stated.isEmpty ? visible : stated
        }
        let types = candidates.compactMap { propertyValueReceiver(for: $0, tables: tables) }
        guard let first = types.first, types.count == candidates.count,
              types.allSatisfy({ identityAcrossRevisions(of: $0, side: scope.side)
                      == identityAcrossRevisions(of: first, side: scope.side) })
        else { return nil }
        return first
    }

    private func propertyValueReceiver(
        for property: LocatedProperty,
        tables: MemberDeclarationTables
    ) -> MemberReceiver? {
        if let imported = property.type.pythonImport {
            return pythonImportedScope(imported, from: property.scope).map(MemberReceiver.propertyType)
        }
        if let local = property.type.scriptClass {
            return .scriptLocalClass(local, isStatic: false)
        }
        guard let name = property.type.name, let type = resolve(type: name, in: property.scope) else { return nil }
        let definitions = tables.definitionScopes[property.scope.family]?[type] ?? []
        let matches = definitions.filter { canSee(type: type, in: $0.path, from: property.scope, named: name) }
        return matches.count == 1 ? matches.first.map(MemberReceiver.propertyType) : nil
    }

    package func pythonImportedScope(_ imported: PythonReceiverImport, from scope: MemberScope) -> MemberScope? {
        let tables = propertyTables(for: scope)
        let definitions = tables.definitionScopes[.python]?[imported.typePath] ?? []
        var classes = definitions.filter {
            MemberImports.module(imported.module, importedBy: scope.path, is: $0.path, family: .python)
        }
        if let module = imported.nestedIn {
            let outer = imported.module.split(separator: ".").last.map(String.init) ?? ""
            let nested = tables.definitionScopes[.python]?[[outer] + imported.typePath] ?? []
            classes.formUnion(nested.filter {
                MemberImports.module(module, importedBy: scope.path, is: $0.path, family: .python)
            })
            return classes.count == 1 ? classes.first : nil
        }
        if imported.classOnly {
            return classes.count == 1 ? classes.first : nil
        }
        let factories = pythonFactories(namedBy: imported, from: scope)
        if classes.count == 1, factories.isEmpty {
            return classes.first
        }
        guard classes.isEmpty, factories.count == 1, let factory = factories.first, let name = factory.result,
              let result = resolve(type: name, in: factory.scope)
        else { return nil }
        let visible = (tables.definitionScopes[.python]?[result] ?? []).filter {
            canSee(type: result, in: $0.path, from: factory.scope, named: name)
        }
        let local = visible.filter { $0.path == factory.scope.path }
        return local.count == 1 ? local.first : visible.count == 1 ? visible.first : nil
    }

    private func pythonFactories(namedBy imported: PythonReceiverImport, from scope: MemberScope)
        -> Set<MemberTypeNames.PythonCallable>
    {
        guard imported.typePath.count == 1, let symbol = imported.typePath.first else { return [] }
        return (typeNames(on: scope.side).pythonCallables[symbol] ?? []).filter {
            (scope.isTest || !$0.scope.isTest)
                && MemberImports.module(imported.module, importedBy: scope.path, is: $0.scope.path, family: .python)
        }
    }

    enum ReceiverIdentity: Hashable {
        case receiver(MemberReceiver)
        case property(MemberFamily, [String], DeclarationUnit)
        case localClass(StableID, isStatic: Bool)
        case scriptImport([String], String, isStatic: Bool)
    }

    enum DeclarationUnit: Hashable {
        case file(String)
        case swiftModule(String)
        case goPackage(GoPackage)
    }

    func identityAcrossRevisions(of receiver: MemberReceiver, side: Side) -> ReceiverIdentity {
        if case let .scriptLocalClass(local, isStatic) = receiver, let id = localScriptClasses.changes[side]?[local] {
            return .localClass(id, isStatic: isStatic)
        }
        if case let .scriptImportedType(scope, isStatic) = receiver {
            return .scriptImport(scope.typePath, scope.path, isStatic: isStatic)
        }
        guard case let .propertyType(scope) = receiver else { return .receiver(receiver) }
        let unit: DeclarationUnit = switch scope.family {
        case .swift: Self.swiftUnit(ofPath: scope.path).map(DeclarationUnit.swiftModule) ?? .file(scope.path)
        case .go: typeNames(on: scope.side).goPackage(of: scope.path)
            .map(DeclarationUnit.goPackage) ?? .file(scope.path)
        case .script, .python: .file(scope.path)
        }
        return .property(scope.family, scope.typePath, unit)
    }

    package func sameUnit(path: String, as declaration: MemberScope) -> Bool {
        switch declaration.family {
        case .swift:
            if let module = Self.swiftUnit(ofPath: declaration.path) {
                return Self.swiftUnit(ofPath: path) == module
            }
            if path == declaration.path {
                return true
            }
            guard Self.swiftUnit(ofPath: path) == nil, declaration.isTest || !SourcePathRole.isTest(path)
            else { return false }
            let definitions = propertyTables(for: declaration).definitionScopes[.swift]?[declaration.typePath]
            return definitions == [declaration]
        case .go:
            return canSeeGoDeclaration(in: path, from: declaration)
        case .script, .python:
            return path == declaration.path
        }
    }
}
