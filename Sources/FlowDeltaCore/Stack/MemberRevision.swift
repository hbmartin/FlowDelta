/// Languages whose members can refer to each other's: TypeScript and JavaScript share one family.
enum MemberFamily: Hashable, Sendable {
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

/// What a member read's receiver says about the type it reads.
enum MemberReceiver: Hashable {
    /// `self`, `this`, `Self`, `cls` or a Go method's receiver, as the reader's type; a known or capitalized type name
    /// or a Swift alias of one; or a constructor call or a call whose result type the analyzed files declare.
    case type(String)
    /// A variable, which names no type unless it is a type's name with a lowercase first letter.
    case variable(String)
    /// A Swift implicit member or key path such as `.python` or `\.depth`, whose type the context gives.
    case implicit
    /// A subscript result or a call whose type is unknown, an imported module or package, `super`, or a well-known
    /// global such as `console`.
    case opaque
}

/// The type names that the analyzed files declare on either side, by family, the Swift type aliases they declare,
/// such as `typealias Review = GraphAccessibilityReview`, and the result types their callables declare. A name that
/// aliases two types is no alias.
struct MemberTypeNames {
    private(set) var declared: [MemberFamily: Set<String>] = [:]
    private(set) var aliases: [String: String] = [:]
    /// The result types each callable name declares, by family.
    private var results: [MemberFamily: [String: Set<String>]] = [:]

    init(files: [FileFlowDelta]) {
        var ambiguous: Set<String> = []
        for file in files {
            for snapshot in [file.comparison.old, file.comparison.new] where snapshot?.language == .swift {
                for alias in MemberImports.aliases(in: snapshot?.text ?? "") {
                    if aliases[alias.name, default: alias.target] != alias.target {
                        ambiguous.insert(alias.name)
                    }
                    aliases[alias.name] = alias.target
                }
            }
        }
        for name in ambiguous {
            aliases[name] = nil
        }
    }

    mutating func insert(_ type: String, family: MemberFamily) {
        declared[family, default: []].insert(type)
    }

    mutating func insert(result type: String, of callable: String, family: MemberFamily) {
        results[family, default: [:]][callable, default: []].insert(type)
    }

    /// The type that every callable of the name declares as its result, or nil when they declare none or several.
    func result(of callable: String, family: MemberFamily) -> String? {
        guard let types = results[family]?[callable], types.count == 1 else { return nil }
        return types.first
    }
}

/// A member that a changed entity adds, changes or removes.
struct MemberDefinition {
    enum Change {
        case added, changed, removed
        /// Only the member's value or body changed, so a new read of it builds without the change.
        case body
    }

    let entity: StableID
    let member: String
    /// The name of the type the member belongs to.
    let container: String
    let family: MemberFamily
    /// Whether the member is the method entity itself, rather than a declaration in a type's or method's body.
    let isMethod: Bool
    let change: Change
    /// Whether both the base and the target declare the definer.
    let isModified: Bool
}

/// A member that a changed entity starts or stops reading.
struct MemberUse {
    let entity: StableID
    let member: String
    let family: MemberFamily
    /// The receivers that the side reading the member more often reads it through more often: the target's, for a
    /// read that starts.
    let receivers: Set<MemberReceiver>
    /// The type the reader is or is in.
    let selfType: String?
    /// The identifiers in the reader's tokens and declaration header, which name the type an implicit member reads.
    let names: Set<String>
    /// Whether the reader stops reading the member, rather than starts.
    let isGone: Bool
}

/// A revision's member declarations on both sides of its analyzed files, unchanged entities included, and its
/// changed entities' member definitions and uses.
struct MemberRevision {
    /// Definitions by member name, in path and source order.
    private(set) var definitions: [String: [MemberDefinition]] = [:]
    /// Uses in path and source order, then member order.
    private(set) var uses: [MemberUse] = []
    /// The types that declare each member, by family, in the base and the target.
    private var base: [MemberFamily: [String: Set<String>]] = [:]
    private var target: [MemberFamily: [String: Set<String>]] = [:]

    init(files: [FileFlowDelta]) {
        var typeNames = MemberTypeNames(files: files)
        for file in files {
            Self.index(file.entityChanges.compactMap(\.old), into: &base, typeNames: &typeNames)
            Self.index(file.entityChanges.compactMap(\.new), into: &target, typeNames: &typeNames)
        }
        for file in files {
            let olds = file.entityChanges.compactMap(\.old)
            let news = file.entityChanges.compactMap(\.new)
            let readers = (
                base: MemberReader(entities: olds, snapshot: file.comparison.old, typeNames: typeNames),
                target: MemberReader(entities: news, snapshot: file.comparison.new, typeNames: typeNames)
            )
            for change in file.entityChanges where change.kind != .unchanged {
                guard let id = change.entityID else { continue }
                for definition in Self.definitions(of: change, id: id, base: olds, target: news) {
                    definitions[definition.member, default: []].append(definition)
                }
                uses += Self.uses(of: change, id: id, base: readers.base, target: readers.target)
            }
        }
    }

    /// The only type that declares the member on either side, when only the side a use reads declares it: a member
    /// new by name for a read that starts, or gone by name for one that stops.
    func soleContainer(of member: String, family: MemberFamily, isGone: Bool) -> String? {
        let before = base[family]?[member] ?? []
        let after = target[family]?[member] ?? []
        let (present, absent) = isGone ? (before, after) : (after, before)
        guard absent.isEmpty, present.count == 1 else { return nil }
        return present.first
    }

    // MARK: Declarations

    private static func index(
        _ entities: [SourceEntity],
        into declared: inout [MemberFamily: [String: Set<String>]],
        typeNames: inout MemberTypeNames
    ) {
        for entity in entities {
            guard let language = SourceLanguage(path: entity.path) else { continue }
            let family = MemberFamily(language)
            if let type = MemberDeclarations.ownType(of: entity) {
                typeNames.insert(type, family: family)
            }
            if let result = MemberDeclarations.resultType(of: entity, language: language) {
                typeNames.insert(result: result, of: entity.name, family: family)
            }
            guard let container = MemberDeclarations.container(of: entity),
                  !MemberDeclarations.isLocal(entity, in: entities)
            else { continue }
            var names = Set(MemberDeclarations.declarations(in: entity, language: language, entities: entities).keys)
            if let method = MemberDeclarations.methodName(of: entity) {
                names.insert(method)
            }
            for name in names {
                declared[family, default: [:]][name, default: []].insert(container)
            }
        }
    }

    /// The members a change adds, changes or removes, in name order.
    private static func definitions(
        of change: EntityChange,
        id: StableID,
        base olds: [SourceEntity],
        target news: [SourceEntity]
    ) -> [MemberDefinition] {
        guard let entity = change.new ?? change.old, let language = SourceLanguage(path: entity.path),
              let container = MemberDeclarations.container(of: entity)
        else { return [] }
        let old = change.old.flatMap { MemberDeclarations.isLocal($0, in: olds) ? nil : $0 }
        let new = change.new.flatMap { MemberDeclarations.isLocal($0, in: news) ? nil : $0 }
        var changes = MemberDeclarations.changes(
            from: old.map { MemberDeclarations.declarations(in: $0, language: language, entities: olds) } ?? [:],
            to: new.map { MemberDeclarations.declarations(in: $0, language: language, entities: news) } ?? [:]
        )
        var methods: Set<String> = []
        let oldMethod = old.flatMap(MemberDeclarations.methodName(of:))
        let newMethod = new.flatMap(MemberDeclarations.methodName(of:))
        if let newMethod, newMethod != oldMethod {
            changes[newMethod] = .added
            methods.insert(newMethod)
        }
        if let oldMethod, oldMethod != newMethod {
            changes[oldMethod] = .removed
            methods.insert(oldMethod)
        }
        if let old, let new, let newMethod, newMethod == oldMethod {
            changes[newMethod] = MemberDeclarations.hasSameSignature(old, as: new) ? .body : .changed
            methods.insert(newMethod)
        }
        return changes.keys.sorted().compactMap { name in
            changes[name].map { kind in
                MemberDefinition(
                    entity: id,
                    member: name,
                    container: container,
                    family: MemberFamily(language),
                    isMethod: methods.contains(name),
                    change: kind,
                    isModified: change.old != nil && change.new != nil
                )
            }
        }
    }

    // MARK: Uses

    /// The members the change starts reading, then those it stops reading, each in name order.
    private static func uses(
        of change: EntityChange,
        id: StableID,
        base: MemberReader,
        target: MemberReader
    ) -> [MemberUse] {
        guard let entity = change.new ?? change.old, let language = SourceLanguage(path: entity.path) else {
            return []
        }
        let before = change.old.map { base.reads(of: $0, language: language) }
        let after = change.new.map { target.reads(of: $0, language: language) }
        func changed(_ reads: MemberReads?, over other: MemberReads?, isGone: Bool) -> [MemberUse] {
            guard let reads else { return [] }
            return reads.receivers.keys.sorted().compactMap { member in
                let receivers = reads.receivers[member] ?? []
                let former = other?.receivers[member] ?? []
                guard receivers.count > former.count else { return nil }
                // Only the receivers that the side reads more often say which type the new reads are about.
                let added = receivers.filter { receiver in
                    receivers.count { $0 == receiver } > former.count { $0 == receiver }
                }
                return MemberUse(
                    entity: id,
                    member: member,
                    family: MemberFamily(language),
                    receivers: Set(added),
                    selfType: reads.selfType,
                    names: reads.names,
                    isGone: isGone
                )
            }
        }
        return changed(after, over: before, isGone: false) + changed(before, over: after, isGone: true)
    }
}
