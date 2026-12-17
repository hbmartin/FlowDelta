/// The declaration that owns each function-local class member, with a matched ID for comparing revisions.
struct ScriptLocalClassIndex {
    let membership: [MemberIndex.Side: [StableID: ScriptLocalClassID]]
    let changes: [MemberIndex.Side: [ScriptLocalClassID: StableID]]

    init(entities: [MemberIndex.Side: [ExactPath: [SourceEntity]]], files: [FileFlowDelta]) {
        let classes = entities.mapValues(Self.scriptClassMembership)
        var classChanges: [MemberIndex.Side: [ScriptLocalClassID: StableID]] = [:]
        for file in files {
            for change in file.entityChanges {
                guard let id = change.entityID else { continue }
                for (side, entity) in [(MemberIndex.Side.base, change.old), (.target, change.new)] {
                    guard let entity, entity.kind == .type, let local = classes[side]?[entity.id] else { continue }
                    classChanges[side, default: [:]][local] = id
                }
            }
        }
        membership = classes
        changes = classChanges
    }

    private static func scriptClassMembership(_ files: [ExactPath: [SourceEntity]]) -> [StableID: ScriptLocalClassID] {
        var members: [StableID: ScriptLocalClassID] = [:]
        for (file, entities) in files {
            let path = file.path
            guard let language = SourceLanguage(path: path), MemberFamily(language) == .script,
                  entities.contains(where: { $0.kind == .type && $0.body.kind == "class_body" })
            else { continue }
            var open: [SourceEntity] = []
            var callableDepth = 0
            let sorted = entities.sorted {
                ($0.range.start, $1.range.end, $0.id) < ($1.range.start, $0.range.end, $1.id)
            }
            for entity in sorted {
                while let parent = open.last,
                      parent.range.end < entity.range.end || parent.range == entity.range
                {
                    open.removeLast()
                    if MemberDeclarations.isCallable(parent.kind) {
                        callableDepth -= 1
                    }
                }
                if entity.kind == .type, entity.body.kind == "class_body", callableDepth > 0 {
                    members[entity.id] = ScriptLocalClassID(path: path, offset: entity.range.start.utf16Offset)
                } else if entity.kind == .method, let parent = open.last, parent.kind == .type {
                    members[entity.id] = members[parent.id]
                }
                if MemberDeclarations.isCallable(entity.kind) {
                    callableDepth += 1
                }
                open.append(entity)
            }
        }
        return members
    }
}

package extension MemberIndex {
    /// The local class an entity declares or directly belongs to.
    func scriptLocalClass(of entity: SourceEntity, side: Side) -> ScriptLocalClassID? {
        localScriptClasses.membership[side]?[entity.id]
    }
}
