extension ScriptInvocationEffects {
    func merged(_ paths: [Path]) -> [Path] {
        var order: [Exit] = []
        var groups: [Exit: [Path]] = [:]
        for path in paths {
            if groups[path.exit] == nil {
                order.append(path.exit)
            }
            groups[path.exit, default: []].append(path)
        }
        return order.compactMap { exit in
            guard let group = groups[exit], let first = group.first else { return nil }
            let iterator = group.dropFirst().reduce(first.returnedIterator) {
                ScriptIteratorFact.joined($0, $1.returnedIterator)
            }
            return Path(exit: exit, state: joined(group.map(\.state)), returnedIterator: iterator)
        }
    }

    func applying(_ transfer: State, to initial: State) -> State {
        var result = initial
        if flow.hasAsyncIterators {
            for (location, value) in transfer.values {
                updateCallback(value, at: location, in: &result)
            }
        } else {
            result.values.merge(transfer.values, uniquingKeysWith: { _, new in new })
        }
        result.receiverHints.merge(transfer.receiverHints, uniquingKeysWith: { _, new in new })
        result.initialized.formUnion(transfer.initialized)
        result.maybeInitialized.formUnion(transfer.maybeInitialized)
        result.writes.formUnion(transfer.writes)
        result.detached.formUnion(transfer.detached)
        if result.uninterrupted {
            result.definite.formUnion(transfer.definite)
        }
        result.uninterrupted = result.uninterrupted && transfer.uninterrupted
        result.iteratorFrame = transfer.iteratorFrame
        return result
    }
}
