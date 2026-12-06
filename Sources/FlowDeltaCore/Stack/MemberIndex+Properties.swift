extension MemberIndex {
    func propertyReceiver(
        _ member: String, on owner: MemberReceiver, isStatic: Bool, from scope: MemberScope
    ) -> MemberReceiver? {
        let root: [String]
        let written: String?
        let exact: MemberScope?
        switch owner {
        case let .type(name):
            guard let path = resolve(type: name, in: scope) else { return nil }
            (root, written, exact) = (path, name, nil)
        case let .owner(path):
            (root, written, exact) = (path, nil, nil)
        case let .propertyType(declaration):
            (root, written, exact) = (declaration.typePath, nil, declaration)
        default:
            return nil
        }
        let path = scope.family == .go ? goMemberOwner(member, receiver: root, scope: exact ?? scope) ?? root : root
        let tables = propertyTables(for: scope)
        let visible = tables.properties[scope.family]?[path]?[member, default: []].filter { property in
            guard property.type.isStatic == isStatic || scope.family == .python && !isStatic else { return false }
            if let exact {
                return sameUnit(path: property.scope.path, as: exact)
            }
            return canSee(type: path, in: property.scope.path, from: scope, named: written)
        } ?? []
        let stated = visible.filter(\.type.isExplicit)
        let candidates = stated.isEmpty ? visible : stated
        let types = candidates.compactMap { property -> MemberScope? in
            guard let name = property.type.name, let type = resolve(type: name, in: property.scope) else { return nil }
            let definitions = tables.definitionScopes[scope.family]?[type] ?? []
            let matches = definitions.filter { canSee(type: type, in: $0.path, from: property.scope, named: name) }
            return matches.count == 1 ? matches.first : nil
        }
        guard let first = types.first, types.count == candidates.count,
              types.allSatisfy({ $0.typePath == first.typePath && sameUnit(path: $0.path, as: first) })
        else { return nil }
        return .propertyType(first)
    }

    enum ReceiverIdentity: Hashable {
        case receiver(MemberReceiver)
        case property(MemberFamily, [String], DeclarationUnit)
        case localClass(StableID, isStatic: Bool)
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
