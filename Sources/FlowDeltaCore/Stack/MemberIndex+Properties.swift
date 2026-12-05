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

    package func sameUnit(path: String, as declaration: MemberScope) -> Bool {
        switch declaration.family {
        case .swift:
            guard let module = Self.swiftUnit(ofPath: declaration.path) else { return path == declaration.path }
            return Self.swiftUnit(ofPath: path) == module
        case .go:
            return canSeeGoDeclaration(in: path, from: declaration)
        case .script, .python:
            return path == declaration.path
        }
    }
}
