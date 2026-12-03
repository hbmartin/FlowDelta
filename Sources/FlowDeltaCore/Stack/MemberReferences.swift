import Foundation

/// A changed entity's new use of a member that another changed entity adds or changes, such as a function's new
/// `branch.flowCaseSourceHeader` and the extension that adds that computed property.
package struct MemberReference: Comparable, Hashable, Sendable {
    /// The entity whose new body uses the member.
    package let user: StableID
    /// The entity that adds or changes the member.
    package let definer: StableID
    package let member: String

    package init(user: StableID, definer: StableID, member: String) {
        self.user = user
        self.definer = definer
        self.member = member
    }

    package static func < (lhs: MemberReference, rhs: MemberReference) -> Bool {
        (lhs.user, lhs.definer, lhs.member) < (rhs.user, rhs.definer, rhs.member)
    }
}

/// Finds the member references between a revision's changed entities, which neither the call graph nor bare name
/// references see.
///
/// A member is a property, method or case. It is a method entity, or a declaration in a type's own body that is not
/// an entity of its own: a Swift stored or computed property, protocol property or enum case, a TypeScript or
/// JavaScript field, a Python class attribute or a Go struct field or interface method. A Python `self.name = …` or
/// a script `this.name = …` assignment in a method also declares one.
///
/// An entity **defines** a member it adds or whose declaration's tokens change; a changed method entity defines
/// itself, unless it is a local function inside another callable. An entity **uses** a member when its new body
/// reads `.name` more often than its base body did. A use links to a definer, other than the user itself, when:
/// - the receiver names the definer's type: `self`, `this`, `Self` or `cls` inside that type, or the type's name, or
///   that name with a lowercase first letter; or
/// - no other changed entity defines a member of that name, and the name is not one of `commonNames`.
///
/// A Swift implicit member such as `.python`, with no receiver, names a case or static member of the type the
/// context expects, so it links only to a declaration in a type's body, not to a method entity.
///
/// Uses and definers link only within a language, except that TypeScript and JavaScript link to each other.
package enum MemberReferences {
    /// Member names that standard collections, strings and results share, so that a use through an unknown receiver
    /// says nothing about which type it reads.
    package static let commonNames: Set<String> = [
        "add", "append", "count", "contains", "data", "description", "error", "filter", "first", "forEach", "get",
        "has", "id", "includes", "index", "isEmpty", "items", "join", "key", "keys", "kind", "last", "length", "map",
        "message", "name", "next", "path", "pop", "push", "rawValue", "reduce", "remove", "result", "set", "size",
        "slice", "sort", "sorted", "split", "string", "text", "toString", "type", "update", "value", "values"
    ]

    /// The links in user, definer and member order.
    package static func references(in files: [FileFlowDelta]) -> [MemberReference] {
        var definitions: [String: [Definition]] = [:]
        var uses: [Use] = []
        for file in files {
            let olds = file.entityChanges.compactMap(\.old)
            let news = file.entityChanges.compactMap(\.new)
            for change in file.entityChanges where change.kind != .unchanged {
                guard let id = change.entityID else { continue }
                for definition in definedMembers(of: change, id: id, base: olds, target: news) {
                    definitions[definition.member, default: []].append(definition)
                }
                uses += newUses(of: change, id: id, base: olds, target: news)
            }
        }
        var found: Set<MemberReference> = []
        for use in uses {
            for definition in definers(of: use, among: definitions[use.member] ?? []) {
                found.insert(MemberReference(user: use.entity, definer: definition.entity, member: use.member))
            }
        }
        return found.sorted()
    }

    /// The definitions a use links to: those whose type its receivers name, or else the only one, unless its name is
    /// common.
    private static func definers(of use: Use, among definitions: [Definition]) -> [Definition] {
        let candidates = definitions.filter { definition in
            definition.entity != use.entity && definition.language == use.language
                && !(use.isImplicit && definition.isMethod)
        }
        let named = candidates.filter {
            use.receivers.contains($0.container) || use.receivers.contains(lowercasingFirst($0.container))
        }
        if named.isEmpty, candidates.count == 1, !commonNames.contains(use.member) {
            return candidates
        }
        return named
    }

    private struct Definition {
        let entity: StableID
        let member: String
        /// The name of the type the member belongs to.
        let container: String
        let language: LanguageFamily
        /// Whether the member is the method entity itself, rather than a declaration in its or its type's body.
        let isMethod: Bool
    }

    private struct Use {
        let entity: StableID
        let member: String
        /// The type names that the receivers of the new uses name.
        let receivers: Set<String>
        let language: LanguageFamily
        /// Whether every use is a Swift implicit member, with no receiver.
        let isImplicit: Bool
    }

    private struct Access {
        /// The type the receiver names, if it names one.
        let receiver: String?
        /// Whether the access is a Swift implicit member such as `.python`.
        let isImplicit: Bool
    }

    /// Languages whose members can refer to each other's.
    private enum LanguageFamily {
        case swift, script, python, go

        init(_ language: SourceLanguage) {
            switch language {
            case .swift: self = .swift
            case .typescript, .javascript: self = .script
            case .python: self = .python
            case .go: self = .go
            }
        }
    }

    // MARK: Definitions

    /// The members a change adds or changes, in name order. None when the entity is not in a type, or is a local
    /// function.
    private static func definedMembers(
        of change: EntityChange,
        id: StableID,
        base: [SourceEntity],
        target: [SourceEntity]
    ) -> [Definition] {
        guard let new = change.new, let language = SourceLanguage(path: new.path),
              let container = ownType(of: new) ?? new.resolvedContainerPath.last, !isLocal(new, in: target)
        else { return [] }
        let added = declarations(in: new, language: language, entities: target)
        let former = change.old.map { declarations(in: $0, language: language, entities: base) } ?? [:]
        var names = Set(added.compactMap { name, tokens in former[name] == tokens ? nil : name })
        let method = new.kind == .method && isIdentifier(new.name) ? new.name : nil
        if let method {
            names.insert(method)
        }
        return names.sorted().map { name in
            Definition(
                entity: id,
                member: name,
                container: container,
                language: LanguageFamily(language),
                isMethod: name == method
            )
        }
    }

    /// Whether the entity is a function declared inside another callable.
    private static func isLocal(_ entity: SourceEntity, in entities: [SourceEntity]) -> Bool {
        entity.kind == .method && entities.contains { other in
            other.id != entity.id && other.path == entity.path && isCallable(other.kind)
                && other.range.start <= entity.range.start && entity.range.end <= other.range.end
        }
    }

    private static func isCallable(_ kind: EntityKind) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration: true
        case .type, .typeExtension, .topLevelBinding: false
        }
    }

    /// The type an entity is, by its last name component, or nil when it is not a type.
    private static func ownType(of entity: SourceEntity) -> String? {
        guard entity.kind == .type || entity.kind == .typeExtension else { return nil }
        return entity.name.split(separator: ".").last.map(String.init) ?? entity.name
    }

    /// The tokens of each member a type's own body or a method's body declares, by member name.
    private static func declarations(
        in entity: SourceEntity,
        language: SourceLanguage,
        entities: [SourceEntity]
    ) -> [String: [String]] {
        let isType = ownType(of: entity) != nil
        guard isType || entity.kind == .method else { return [:] }
        let nested = isType ? nestedRanges(in: entity, entities: entities) : []
        var result: [String: [String]] = [:]
        func visit(_ node: SyntaxNode) {
            if isInside(node, nested) {
                return
            }
            let names = isType
                ? MemberSyntax.typeMembers(declaredBy: node, language: language)
                : MemberSyntax.assignedMembers(declaredBy: node, language: language)
            guard names.isEmpty else {
                let tokens = leaves(of: node).map(\.text)
                for name in names where isIdentifier(name) {
                    result[name, default: []] += tokens
                }
                return
            }
            node.children.forEach(visit)
        }
        visit(entity.body)
        return result
    }

    /// The ranges of the entities declared inside a type, which are not part of the type's own body.
    private static func nestedRanges(in type: SourceEntity, entities: [SourceEntity]) -> [SourceRange] {
        entities.filter {
            $0.id != type.id && $0.path == type.path && type.range.start <= $0.range.start
                && $0.range.end <= type.range.end
        }.map(\.range)
    }

    // MARK: Uses

    /// The members the change's target side reads more often than its base side, with their receivers' types.
    private static func newUses(
        of change: EntityChange,
        id: StableID,
        base: [SourceEntity],
        target: [SourceEntity]
    ) -> [Use] {
        guard let new = change.new, let language = SourceLanguage(path: new.path) else { return [] }
        let added = accesses(in: new, entities: target)
        let former = change.old.map { accesses(in: $0, entities: base) } ?? [:]
        return added.keys.sorted().compactMap { member in
            guard let reads = added[member], reads.count > former[member]?.count ?? 0 else { return nil }
            return Use(
                entity: id,
                member: member,
                receivers: Set(reads.compactMap(\.receiver)),
                language: LanguageFamily(language),
                isImplicit: reads.allSatisfy(\.isImplicit)
            )
        }
    }

    /// Each member the entity's own tokens read after `.` or `?.`, with the type each read's receiver names, if any.
    private static func accesses(in entity: SourceEntity, entities: [SourceEntity]) -> [String: [Access]] {
        let isType = ownType(of: entity) != nil
        let nested = isType ? nestedRanges(in: entity, entities: entities) : []
        let tokens = leaves(of: entity.body, outside: nested)
        let selfType = ownType(of: entity) ?? entity.resolvedContainerPath.last
        var result: [String: [Access]] = [:]
        for index in tokens.indices.dropFirst() where tokens[index].isNamed && isIdentifier(tokens[index].text) {
            let dot = tokens[index - 1]
            guard dot.text == "." || dot.text == "?." else { continue }
            var receiver = index >= 2 ? tokens[index - 2].text : nil
            if receiver == "?" || receiver == "!" {
                receiver = index >= 3 ? tokens[index - 3].text : nil
            }
            let type: String? = switch receiver {
            case "self", "this", "Self", "cls": selfType
            case let .some(name) where isIdentifier(name): name
            default: nil
            }
            // Swift parses an implicit member's dot as a prefix operator.
            let access = Access(receiver: type, isImplicit: dot.fieldName == "operation")
            result[tokens[index].text, default: []].append(access)
        }
        return result
    }

    // MARK: Tokens

    /// The node's leaves in source order, without comments and without the subtrees inside `excluded`.
    private static func leaves(of node: SyntaxNode, outside excluded: [SourceRange] = []) -> [SyntaxNode] {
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

    private static func isInside(_ node: SyntaxNode, _ ranges: [SourceRange]) -> Bool {
        ranges.contains { $0.start <= node.range.start && node.range.end <= $0.end }
    }

    /// The name with its first letter lowercased, as a variable named after its type is spelled.
    private static func lowercasingFirst(_ name: String) -> String {
        name.prefix(1).lowercased() + name.dropFirst()
    }

    /// Whether the text is a member name: a letter, `_`, `$` or a private `#`, then letters, digits, `_` or `$`.
    static func isIdentifier(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard let first = scalars.first,
              first == "_" || first == "$" || first == "#" || CharacterSet.letters.contains(first)
        else { return false }
        return scalars.dropFirst().allSatisfy { $0 == "_" || $0 == "$" || CharacterSet.alphanumerics.contains($0) }
            && (first != "#" || scalars.count > 1)
    }
}
