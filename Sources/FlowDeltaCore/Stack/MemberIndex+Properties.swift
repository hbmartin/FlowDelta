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
        if property.scope.family == .script, let root = type.first,
           scriptModulePaths[property.scope.side]?.mergedPaths[root] != nil
        {
            return matches.min { $0.path < $1.path }.map(MemberReceiver.propertyType)
        }
        return matches.count == 1 ? matches.first.map(MemberReceiver.propertyType) : nil
    }

    package func pythonImportedScope(_ imported: PythonReceiverImport, from scope: MemberScope) -> MemberScope? {
        let tables = propertyTables(for: scope)
        let definitions = tables.definitionScopes[.python]?[imported.typePath] ?? []
        switch imported.origin {
        case let .localClass(declaration):
            guard let definition = definitions.first(where: { $0.path == declaration.path }),
                  ownsPythonClass(imported.typePath, offset: declaration.offset, in: definition)
            else { return nil }
            return definition
        case let .module(module, nestedIn):
            return pythonModuleScope(
                imported, module: module, nestedIn: nestedIn, definitions: definitions, from: scope
            )
        }
    }

    private func pythonModuleScope(
        _ imported: PythonReceiverImport,
        module: String,
        nestedIn: String?,
        definitions: Set<MemberScope>,
        from scope: MemberScope
    ) -> MemberScope? {
        let classes = definitions.filter {
            MemberImports.module(module, importedBy: scope.path, is: $0.path, family: .python)
        }
        if let nestedIn {
            let outer = module.split(separator: ".").last.map(String.init) ?? ""
            let typePath = [outer] + imported.typePath
            let nested = propertyTables(for: scope).definitionScopes[.python]?[typePath] ?? []
            let matches = nested.filter {
                MemberImports.module(nestedIn, importedBy: scope.path, is: $0.path, family: .python)
            }
            if !matches.isEmpty {
                guard matches.count == 1, let nested = matches.first else { return nil }
                switch pythonNamespaces[scope.side]?[nested.path]?.binding(outer) {
                case let .nestedClass(offset):
                    return ownsPythonClass(typePath, offset: offset, in: nested) ? nested : nil
                case .submodule:
                    break
                case .unknown:
                    return nil
                case nil:
                    // Use declaration evidence alone when there is no competing module class.
                    return nested.path.split(separator: "/").last == "__init__.py" && classes.isEmpty ? nested : nil
                }
            }
        }
        if imported.classOnly {
            return classes.count == 1 ? classes.first : nil
        }
        let factories = pythonFactories(in: module, typePath: imported.typePath, from: scope)
        if classes.count == 1, factories.isEmpty {
            return classes.first
        }
        guard classes.isEmpty, factories.count == 1, let factory = factories.first, let name = factory.result,
              let result = resolve(type: name, in: factory.scope)
        else { return nil }
        let visible = (propertyTables(for: scope).definitionScopes[.python]?[result] ?? []).filter {
            canSee(type: result, in: $0.path, from: factory.scope, named: name)
        }
        let local = visible.filter { $0.path == factory.scope.path }
        return local.count == 1 ? local.first : visible.count == 1 ? visible.first : nil
    }

    private func ownsPythonClass(_ typePath: [String], offset: Int, in scope: MemberScope) -> Bool {
        let entities = entities(atPath: scope.path, side: scope.side)
        guard let owner = entities.first(where: {
            $0.kind == .type && $0.name == typePath.first && $0.range.start.utf16Offset == offset
        }) else { return false }
        return typePath.count == 1 || entities.contains {
            $0.kind == .type && Self.typePath(of: $0) == typePath
                && owner.body.range.utf16Range.contains($0.range.start.utf16Offset)
        }
    }

    private func pythonFactories(in module: String, typePath: [String], from scope: MemberScope)
        -> Set<MemberTypeNames.PythonCallable>
    {
        guard typePath.count == 1, let symbol = typePath.first else { return [] }
        return (typeNames(on: scope.side).pythonCallables[symbol] ?? []).filter {
            (scope.isTest || !$0.scope.isTest)
                && MemberImports.module(module, importedBy: scope.path, is: $0.scope.path, family: .python)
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
            let identity = scriptTypeIdentity(of: scope)
            return .scriptImport(identity.type, identity.unit, isStatic: isStatic)
        }
        if case let .pythonImportedType(type) = receiver, case let .localClass(declaration) = type.origin {
            return .property(.python, type.typePath, .file(declaration.path))
        }
        guard case let .propertyType(scope) = receiver else { return .receiver(receiver) }
        let unit: DeclarationUnit = switch scope.family {
        case .swift: Self.swiftUnit(ofPath: scope.path).map(DeclarationUnit.swiftModule) ?? .file(scope.path)
        case .go: typeNames(on: scope.side).goPackage(of: scope.path)
            .map(DeclarationUnit.goPackage) ?? .file(scope.path)
        case .script: .file(scriptTypeIdentity(of: scope).unit)
        case .python: .file(scope.path)
        }
        let type = scope.family == .script ? scriptTypeIdentity(of: scope).type : scope.typePath
        return .property(scope.family, type, unit)
    }

    private func scriptTypeIdentity(of scope: MemberScope) -> (type: [String], unit: String) {
        guard let qualifier = scope.typePath.first, let paths = scriptModulePaths[scope.side],
              paths.mergedPaths[qualifier] != nil
        else { return (scope.typePath, scope.path) }
        if let source = paths.sourceFiles[qualifier] {
            return (Array(scope.typePath.dropFirst()), source)
        }
        return (scope.typePath, qualifier)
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
        case .script:
            if let root = declaration.typePath.first,
               let paths = scriptModulePaths[declaration.side]?.mergedPaths[root]
            {
                return paths.contains(path)
            }
            return path == declaration.path
        case .python:
            return path == declaration.path
        }
    }
}
