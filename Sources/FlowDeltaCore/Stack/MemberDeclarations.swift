/// The members an entity declares, and how a change to it changes them, for `MemberReferences`.
enum MemberDeclarations {
    /// The type an entity is, by its last name component, or nil when it is not a type.
    static func ownType(of entity: SourceEntity) -> String? {
        guard entity.kind == .type || entity.kind == .typeExtension else { return nil }
        return entity.name.split(separator: ".").last.map(String.init) ?? entity.name
    }

    /// The type the entity is or is declared in, or nil when it is neither.
    static func container(of entity: SourceEntity) -> String? {
        ownType(of: entity) ?? entity.resolvedContainerPath.last
    }

    /// The member a method entity is: its name, or nil when it is not a method.
    static func methodName(of entity: SourceEntity) -> String? {
        entity.kind == .method && MemberReferences.isIdentifier(entity.name) ? entity.name : nil
    }

    /// Whether the entity is a function declared inside another callable.
    static func isLocal(_ entity: SourceEntity, in entities: [SourceEntity]) -> Bool {
        entity.kind == .method && entities.contains { other in
            other.id != entity.id && other.path == entity.path && isCallable(other.kind)
                && other.range.start <= entity.range.start && entity.range.end <= other.range.end
        }
    }

    /// Whether two sides of a method declare it alike: the same modifiers, parameters and results.
    static func hasSameSignature(_ old: SourceEntity, as new: SourceEntity) -> Bool {
        old.declarationHeader == new.declarationHeader
    }

    /// The signatures of the members that a type's own body or a method's assignments declare, by member name. A
    /// signature leaves out the member's value, computed body or raw value, so changing those alone keeps it.
    static func declarations(
        in entity: SourceEntity,
        language: SourceLanguage,
        entities: [SourceEntity]
    ) -> [String: Set<String>] {
        let isType = ownType(of: entity) != nil
        guard isType || entity.kind == .method else { return [:] }
        let nested = isType ? nestedRanges(in: entity, entities: entities) : []
        var result: [String: Set<String>] = [:]
        func visit(_ node: SyntaxNode) {
            if isInside(node, nested) {
                return
            }
            let names = isType
                ? MemberSyntax.typeMembers(declaredBy: node, language: language)
                : MemberSyntax.assignedMembers(declaredBy: node, language: language)
            guard names.isEmpty else {
                for name in names where MemberReferences.isIdentifier(name) {
                    let signature = MemberSyntax.signature(of: name, declaredBy: node, language: language)
                    result[name, default: []].insert(signature.joined(separator: " "))
                }
                return
            }
            node.children.forEach(visit)
        }
        visit(entity.body)
        return result
    }

    /// How each member's declarations differ between the sides.
    static func changes(
        from old: [String: Set<String>],
        to new: [String: Set<String>]
    ) -> [String: MemberDefinition.Change] {
        var result: [String: MemberDefinition.Change] = [:]
        for (name, signatures) in new {
            if let former = old[name] {
                if former != signatures {
                    result[name] = .changed
                }
            } else {
                result[name] = .added
            }
        }
        for name in old.keys where new[name] == nil {
            result[name] = .removed
        }
        return result
    }

    /// The ranges of the entities declared inside a type, which are not part of the type's own body.
    static func nestedRanges(in type: SourceEntity, entities: [SourceEntity]) -> [SourceRange] {
        entities.filter {
            $0.id != type.id && $0.path == type.path && type.range.start <= $0.range.start
                && $0.range.end <= type.range.end
        }.map(\.range)
    }

    static func isInside(_ node: SyntaxNode, _ ranges: [SourceRange]) -> Bool {
        ranges.contains { $0.start <= node.range.start && node.range.end <= $0.end }
    }

    /// The node's leaves in source order, without comments and without the subtrees inside `excluded`.
    static func leaves(of node: SyntaxNode, outside excluded: [SourceRange] = []) -> [SyntaxNode] {
        var result: [SyntaxNode] = []
        func visit(_ node: SyntaxNode) {
            if isInside(node, excluded) {
                return
            }
            if node.children.isEmpty {
                if !node.kind.hasSuffix("comment") {
                    result.append(node)
                }
            } else {
                node.children.forEach(visit)
            }
        }
        visit(node)
        return result
    }

    private static func isCallable(_ kind: EntityKind) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration: true
        case .type, .typeExtension, .topLevelBinding: false
        }
    }
}
