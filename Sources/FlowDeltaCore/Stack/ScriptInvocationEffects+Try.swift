extension ScriptInvocationEffects {
    mutating func visitTry(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        let finalizer = node.firstChild(fieldName: "finalizer")
        var protected = context
        protected.hasFinalizer = context.hasFinalizer || finalizer != nil

        let checkpoint = stopCheckpoint()
        let handler = node.firstChild(fieldName: "handler")
        let offset = context.iteratorResume?.site.offset
        if let finalizer, let continued = resumeIteratorFinalizer(finalizer, state: &state, context: context) {
            return continued
        }
        let insideHandler = offset.map { handler?.range.utf16Range.contains($0) == true } ?? false
        let entry = insideHandler ? handler ?? body : body
        let fallsThrough = visit(entry, state: &state, context: protected)
        var paths = takeStops(from: checkpoint)
        if fallsThrough {
            paths.append(Path(exit: .normal, state: state))
        }
        var allWrites = state.writes
        if let handler, !insideHandler {
            let thrown = paths.filter { $0.exit == .thrown }.map(\.state)
            paths.removeAll { $0.exit == .thrown }
            if !thrown.isEmpty {
                var caught = joined(thrown)
                if observedTry == node.id {
                    tryHandlerEntry = caught
                }
                if visit(handler, state: &caught, context: protected) {
                    paths.append(Path(exit: .normal, state: caught))
                }
                paths += takeStops(from: checkpoint)
                allWrites.formUnion(caught.writes)
            }
        }
        if let finalizer {
            if observedTry == node.id {
                let inputs = paths.filter {
                    if case .suspended = $0.exit {
                        return false
                    }
                    return $0.exit != .blocked
                }
                tryFinalizerEntry = joined(inputs.map(\.state))
            }
            paths = finalizeTryPaths(
                finalizer,
                paths: paths,
                writes: &allWrites,
                checkpoint: checkpoint,
                context: context
            )
        }
        return resume(paths, including: allWrites, state: &state)
    }

    private mutating func finalizeTryPaths(
        _ finalizer: SyntaxNode, paths: [Path], writes: inout Set<Mutation>, checkpoint: Int, context: Context
    ) -> [Path] {
        var finalized: [Path] = []
        for var path in merged(paths) {
            writes.formUnion(path.state.writes)
            switch path.exit {
            case .suspended, .blocked:
                finalized.append(path)
            default:
                finalized += finalize(finalizer, path: &path, checkpoint: checkpoint, context: context)
                writes.formUnion(path.state.writes)
            }
        }
        return finalized
    }

    struct IteratorTryUpdates {
        var handler: [Location: ScriptReceiverFlow.Value] = [:]
        var finalizer: [Location: ScriptReceiverFlow.Value] = [:]
        var following: [Location: ScriptReceiverFlow.Value] = [:]
    }

    func iteratorUpdates(in state: State) -> [Location: ScriptCallbackValue] {
        let locations = Set(state.writes.map(\.location).filter {
            ScriptReceiverFlow.isIteratorLocation($0) && !ScriptReceiverFlow.isIteratorResult($0)
        })
        return state.values.filter { locations.contains($0.key) }
    }

    mutating func iteratorTryUpdates(for node: SyntaxNode) -> IteratorTryUpdates {
        observedTry = node.id
        var state = State(values: [:])
        let context = Context(active: [], mode: .completion)
        let continues = visitTry(node, state: &state, context: context)
        guard !exhausted else { return IteratorTryUpdates() }
        return IteratorTryUpdates(
            handler: tryHandlerEntry.map(tryUpdates(in:)) ?? [:],
            finalizer: tryFinalizerEntry.map(tryUpdates(in:)) ?? [:],
            following: continues ? tryUpdates(in: state) : [:]
        )
    }

    private func tryUpdates(in state: State) -> [Location: ScriptReceiverFlow.Value] {
        let iterators = iteratorUpdates(in: state)
        guard !iterators.isEmpty else { return [:] }
        var updates = iterators.mapValues { ScriptReceiverFlow.Value(hint: .init(), callback: $0) }
        for (location, hint) in state.receiverHints where location.scope.contains(offset) {
            updates[location] = ScriptReceiverFlow.Value(hint: hint, callback: capture(location, in: state) ?? .init())
        }
        return updates
    }

    private mutating func finalize(
        _ node: SyntaxNode, path: inout Path, checkpoint: Int, context: Context
    ) -> [Path] {
        if context.structuredIterator {
            var unwinding = context
            unwinding.iteratorUnwind[node.id] = path.exit
            let fallsThrough = visit(node, state: &path.state, context: unwinding)
            return takeStops(from: checkpoint) + (fallsThrough ? [path] : [])
        }
        guard case let .returnedPromise(settlement) = path.exit else {
            let fallsThrough = visit(node, state: &path.state, context: context)
            return takeStops(from: checkpoint) + (fallsThrough ? [path] : [])
        }

        if case let .finalizing(original, .resuming(frame)) = settlement {
            path = Path(
                exit: .returnedPromise(.finalizing(original, .resuming(frame.appending(node)))),
                state: path.state,
                returnedIterator: path.returnedIterator
            )
            return [path]
        }
        var prefix = context
        if context.mode != .synchronousPrefix, Self.isPending(settlement) {
            prefix.mode = .deferredPrefix
        }
        let fallsThrough = visit(node, state: &path.state, context: prefix)
        let body = node.children.first { $0.kind == "statement_block" } ?? node
        var finalized = fallsThrough ? [path] : []
        for replacement in takeStops(from: checkpoint) {
            let finalizer: Finalizer
            switch replacement.exit {
            case let .suspended(site) where context.mode != .synchronousPrefix:
                if let exits = resumeFinalizerTransfers(
                    body,
                    site: site,
                    pending: settlement,
                    originalExit: path.exit,
                    iterator: path.returnedIterator,
                    state: replacement.state,
                    context: context
                ) {
                    finalized += exits
                    continue
                }
                finalizer = .resuming(FinalizerFrame(body: body, site: site, active: context.active))
            case let .returnedPromise(pending) where Self.isPending(settlement):
                finalizer = .returning(pending, adopting: context.isAsync)
            case .returned where context.isAsync && Self.isPending(settlement):
                finalizer = .returningValue
            case .returned where Self.isPending(settlement), .thrown where Self.isPending(settlement),
                 .jump where Self.isPending(settlement):
                // A synchronous abrupt completion can leave a detached async task behind.
                var result = replacement
                widenContinuations([settlement], state: &result.state)
                finalized.append(result)
                continue
            default:
                finalized.append(replacement)
                continue
            }
            finalized.append(Path(
                exit: .returnedPromise(.finalizing(settlement, finalizer)),
                state: replacement.state,
                returnedIterator: Self.iteratorAfterFinalizer(replacement, original: path)
            ))
        }
        return finalized
    }

    private static func iteratorAfterFinalizer(_ replacement: Path, original: Path) -> ScriptIteratorFact? {
        switch replacement.exit {
        case .suspended: original.returnedIterator
        case .returned, .returnedPromise: replacement.returnedIterator
        default: nil
        }
    }

    private mutating func resumeFinalizerTransfers(
        _ body: SyntaxNode,
        site: Suspension,
        pending: Settlement,
        originalExit: Exit,
        iterator: ScriptIteratorFact?,
        state: State,
        context: Context
    ) -> [Path]? {
        guard !controls.isEmpty else { return nil }
        let roots = Self.possibleSuffix(of: body, after: site.offset)
        let transfers = possibleEnclosingTransfers(in: roots, after: site.offset)
        guard !transfers.isEmpty else { return nil }
        var resumed = state
        if let suffix = Self.statements(after: site.offset, in: body) {
            widenContinuations([pending], state: &resumed)
            return resumeAfterAwait(site, statements: suffix, from: resumed, context: context).map { path in
                path.exit == .normal ? Path(exit: originalExit, state: path.state, returnedIterator: iterator) : path
            }
        }
        // This suspension has no replayable suffix. Keep each possible enclosing jump alongside
        // the continuing promise and exceptional paths, with the affected bindings widened.
        widenContinuations([pending], including: roots, state: &resumed)
        let checkpoint = stopCheckpoint()
        for transfer in transfers {
            _ = visitJump(transfer, state: resumed)
        }
        return takeStops(from: checkpoint) + [
            Path(exit: originalExit, state: resumed, returnedIterator: iterator), Path(exit: .thrown, state: resumed)
        ]
    }

    private func possibleEnclosingTransfers(in roots: [SyntaxNode], after offset: Int) -> [SyntaxNode] {
        var pending = roots.map { (node: $0, hasLoop: false, hasSwitch: false) }
        var result: [SyntaxNode] = []
        while let (node, hasLoop, hasSwitch) = pending.popLast() {
            guard !ScriptReceiverFlow.callables.contains(node.kind) else { continue }
            let breaking = node.kind == "break_statement"
            if breaking || node.kind == "continue_statement", node.range.start.utf16Offset >= offset {
                if let label = node.firstChild(fieldName: "label")?.text {
                    if controls.contains(where: { $0.labels.contains(label) && (breaking || $0.isLoop) }) {
                        result.append(node)
                    }
                } else if !hasLoop, !breaking || !hasSwitch {
                    result.append(node)
                }
            }
            let loop = hasLoop || ScriptLoopCallbacks.loops.contains(node.kind)
            let switchBody = hasSwitch || node.kind == "switch_statement"
            pending += node.children.filter(Self.isOperand).map { ($0, loop, switchBody) }
        }
        return result
    }
}
