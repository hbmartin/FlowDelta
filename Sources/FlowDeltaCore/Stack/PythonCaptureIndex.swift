/// Lexical captures belong to one file and revision. Compute a callable's contribution only when it encloses an entity.
package struct PythonCaptureIndex: Sendable {
    private var captures: [StableID: Set<String>] = [:]
    let enclosed: Set<StableID>

    init(_ entities: [SourceEntity]) {
        var parents: [SourceEntity] = []
        var childCaptures: [StableID: Set<String>] = [:]
        var enclosed: Set<StableID> = []
        let ordered = entities.sorted {
            ($0.range.start, $1.range.end, $0.id) < ($1.range.start, $0.range.end, $1.id)
        }
        for entity in ordered {
            while let parent = parents.last,
                  parent.body.range.start > entity.range.start || parent.body.range.end < entity.range.end
                  || parent.range == entity.range
            {
                parents.removeLast()
            }
            if let parent = parents.last {
                let names: Set<String>
                if let cached = childCaptures[parent.id] {
                    names = cached
                } else {
                    let lexical = PythonReceiverFlow.lexicalNames(in: parent.body)
                    names = (captures[parent.id] ?? []).subtracting(lexical.globals)
                        .union(lexical.locals).union(parent.parameterNames ?? [])
                    childCaptures[parent.id] = names
                }
                if !names.isEmpty {
                    captures[entity.id] = names
                }
                enclosed.insert(entity.id)
            }
            if MemberDeclarations.isCallable(entity.kind) {
                parents.append(entity)
            }
        }
        self.enclosed = enclosed
    }

    func names(for entity: SourceEntity) -> Set<String> {
        captures[entity.id] ?? []
    }
}
