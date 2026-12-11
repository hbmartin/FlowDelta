/// Module imports are consulted after lexical lookup so parameters and locals can still shadow them.
package struct PythonReceiverNamespace: Sendable {
    enum Value: Equatable, Sendable {
        case imported(MemberReceiverBindings.PythonImportBinding)
        case localClass(PythonModuleClass)
        case callable(Int)
        case unknown
    }

    struct Event: Sendable {
        let offset: Int
        let value: Value
    }

    struct WriteEvent: Sendable {
        let offset: Int
        let writes: [PythonExecutionKind: Set<String>]
    }

    private let events: [String: [Event]]
    private let callables: [Int: PythonCallableEffects]
    private let classes: [Int: PythonDefinitionFacts.Class]
    private let firstBindings: [String: Int]
    private let firstWildcard: Int?
    private let writeEvents: [String: [WriteEvent]]
    private var eager = false

    package init() {
        self.init(events: [:], callables: [:], classes: [:], firstBindings: [:], firstWildcard: nil, writeEvents: [:])
    }

    init(
        events: [String: [Event]],
        callables: [Int: PythonCallableEffects],
        classes: [Int: PythonDefinitionFacts.Class],
        firstBindings: [String: Int],
        firstWildcard: Int?,
        writeEvents: [String: [WriteEvent]]
    ) {
        self.events = events.mapValues { $0.sorted { $0.offset < $1.offset } }
        self.callables = callables
        self.classes = classes
        self.firstBindings = firstBindings
        self.firstWildcard = firstWildcard
        self.writeEvents = writeEvents.mapValues { $0.sorted { $0.offset < $1.offset } }
    }

    func classFacts(at offset: Int) -> PythonDefinitionFacts.Class? {
        classes[offset]
    }

    func possibleGlobalWrites(of name: String, at offset: Int) -> [PythonExecutionKind: Set<String>] {
        writeEvents[name]?.last { !eager || $0.offset <= offset }?.writes ?? [:]
    }

    func hasLaterBinding(_ name: String, after offset: Int) -> Bool {
        eager && (events[name]?.last?.offset ?? offset) > offset
    }

    func allCallableWrites(of name: String) -> Set<String> {
        writeEvents[name, default: []].reduce(into: []) { result, event in
            for writes in event.writes.values {
                result.formUnion(writes)
            }
        }
    }

    func callable(at offset: Int) -> PythonCallableEffects? {
        callables[offset]
    }

    func callable(named name: String, at offset: Int) -> PythonCallableEffects? {
        guard case let .callable(declaration) = event(name, at: offset)?.value else { return nil }
        return callables[declaration]
    }

    func inExecutionOrder(_ eager: Bool) -> Self {
        var result = self
        result.eager = eager
        return result
    }

    func nonImportBinding(_ name: String, at offset: Int) -> MemberReceiverBindings.Binding? {
        let binding = binding(name, at: offset)
        return binding?.pythonImport == nil ? binding : nil
    }

    private func event(_ name: String, at offset: Int) -> Event? {
        guard let history = events[name], let final = history.last else { return nil }
        let event: Event
        if eager {
            var low = 0
            var high = history.count
            while low < high {
                let middle = low + (high - low) / 2
                if history[middle].offset <= offset {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            guard low > 0 else { return nil }
            event = history[low - 1]
        } else {
            event = final
        }
        return event
    }

    /// Whether the module's last binding of the name leaves its value unknown, as a conditional import over a class
    /// does, so that no declaration of the name says what an importer reads.
    func endsUnknown(_ name: String) -> Bool {
        events[name]?.last?.value == .unknown
    }

    func containsBinding(_ name: String, at offset: Int) -> Bool {
        let first = min(firstBindings[name] ?? Int.max, firstWildcard ?? Int.max)
        return first != Int.max && (!eager || first <= offset)
    }

    func binding(_ name: String, at offset: Int) -> MemberReceiverBindings.Binding? {
        guard let event = event(name, at: offset) else { return nil }
        var binding = MemberReceiverBindings.Binding(
            hint: ReceiverTypeHint(), evidence: .known, from: event.offset, through: Int.max, scopeStart: nil
        )
        switch event.value {
        case let .imported(origin): binding.pythonImport = origin
        case let .localClass(declaration): binding.pythonModuleClass = declaration
        case .callable: return nil
        case .unknown: break
        }
        return binding
    }
}
