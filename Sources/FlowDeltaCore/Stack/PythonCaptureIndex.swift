/// The bindings a nested Python function starts with for the names it reads from its enclosing functions.
package struct PythonCapturedBindings: Sendable {
    let states: PythonReceiverFlow.Bindings

    package init() {
        states = [:]
    }

    init(_ states: PythonReceiverFlow.Bindings) {
        self.states = states
    }
}

/// Lexical captures belong to one file and revision. A callable's flow runs here only when an entity it encloses reads
/// a name it binds, and at most once.
///
/// A nested function sees an enclosing function's binding at its definition for a name bound there once, before the
/// definition. Any other captured name is unknown, since a closure reads late, and still hides a module-level name.
package struct PythonCaptureIndex: Sendable {
    private var captures: [StableID: PythonCapturedBindings] = [:]
    let enclosed: Set<StableID>

    init(_ entities: [SourceEntity], namespace: PythonReceiverNamespace = PythonReceiverNamespace()) {
        var parents: [SourceEntity] = []
        var childCaptures: [StableID: Set<String>] = [:]
        var flows: [StableID: PythonReceiverFlow] = [:]
        var writeSites: [StableID: [String: [Int]]] = [:]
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
                    names = Set((captures[parent.id]?.states ?? [:]).keys).subtracting(lexical.globals)
                        .union(lexical.locals).union(parent.parameterNames ?? [])
                    childCaptures[parent.id] = names
                }
                let read = names.isEmpty ? [] : PythonReceiverFlow.identifiers(in: entity.body).intersection(names)
                if !read.isEmpty {
                    if flows[parent.id] == nil {
                        flows[parent.id] = MemberReceiverBindings.pythonFlow(
                            of: parent, captured: captures[parent.id]?.states ?? [:], namespace: namespace
                        )
                        writeSites[parent.id] = PythonReceiverFlow.writeSites(
                            in: parent.body, parameters: Set(parent.parameterNames ?? [])
                        )
                    }
                    let flow = flows[parent.id]
                    let sites = writeSites[parent.id] ?? [:]
                    let offset = entity.range.start.utf16Offset
                    captures[entity.id] = PythonCapturedBindings(Dictionary(uniqueKeysWithValues: read.map { name in
                        guard PythonReceiverFlow.isStable(sites[name], before: offset),
                              let binding = flow?.binding(name, at: offset)
                        else { return (name, PythonReceiverFlow.State.unknown) }
                        return (name, PythonReceiverFlow.State(binding))
                    }))
                }
                enclosed.insert(entity.id)
            }
            if MemberDeclarations.isCallable(entity.kind) {
                parents.append(entity)
            }
        }
        self.enclosed = enclosed
    }

    func bindings(for entity: SourceEntity) -> PythonCapturedBindings {
        captures[entity.id] ?? PythonCapturedBindings()
    }
}
