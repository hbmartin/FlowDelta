extension ScriptInvocationEffects {
    enum OperandResult: Hashable {
        case value(ScriptCallbackValue.Truth)
        case promise(Settlement)
        case unknown

        var truth: ScriptCallbackValue.Truth {
            switch self {
            case let .value(truth): truth
            case .promise: .truthy
            case .unknown: .unknown
            }
        }
    }

    struct State {
        var values: [Location: ScriptCallbackValue] {
            didSet { replayRevision = nil }
        }

        // Bulk changes without a journal entry invalidate earlier capture snapshots.
        var replayRevision: Int?
        var captureRevision: Int? {
            values.isEmpty ? 0 : replayRevision
        }

        var receiverHints: [Location: ReceiverTypeHint] = [:]
        var initialized: Set<Location> = []
        var maybeInitialized: Set<Location> = []
        var writes: Set<Mutation> = []
        var definite: Set<StableID> = []
        var detached: Set<Mutation> = []
        var results: [StableID: [OperandResult]] = [:]
        var uninterrupted = true
        var iteratorFrame: ScriptIteratorFact.Frame?
    }

    func joined(_ paths: [State]) -> State {
        guard var result = paths.first else { return State(values: [:]) }
        for path in paths.dropFirst() {
            let locations = Set(result.values.keys).union(path.values.keys)
            var values: [Location: ScriptCallbackValue] = [:]
            for location in locations {
                let left = capture(location, in: result) ?? ScriptCallbackValue()
                let right = capture(location, in: path) ?? ScriptCallbackValue()
                values[location] = left.joined(with: right)
            }
            result.values = values
            for location in Set(result.receiverHints.keys).union(path.receiverHints.keys) {
                let first = receiverHint(at: location, in: result)
                let second = receiverHint(at: location, in: path)
                result.receiverHints[location] = first == second ? first : .init()
            }
            result.initialized.formIntersection(path.initialized)
            result.maybeInitialized.formUnion(path.maybeInitialized)
            result.writes.formUnion(path.writes)
            result.detached.formUnion(path.detached)
            for id in Set(result.results.keys).union(path.results.keys) {
                let accumulated = result.results[id] ?? [.unknown]
                var seen = Set(accumulated)
                result.results[id] = accumulated + (path.results[id] ?? [.unknown]).filter { seen.insert($0).inserted }
            }
            result.definite.formIntersection(path.definite)
            result.uninterrupted = result.uninterrupted && path.uninterrupted
        }
        return result
    }

    @discardableResult
    func updateCallback(_ value: ScriptCallbackValue, at location: Location, in state: inout State) -> Bool {
        let prior = state.captureRevision
        let changed = state.values.updateValue(value, forKey: location) != value
        if flow.hasAsyncIterators {
            state.replayRevision = changed ? flow.iteratorPreviews.replayChanged(location, after: prior) : prior
        }
        return changed
    }

    func receiverHint(at location: Location, in state: State) -> ReceiverTypeHint {
        state.receiverHints[location] ?? flow.binding(location.name, at: offset, in: location.scope)?.hint ?? .init()
    }
}
