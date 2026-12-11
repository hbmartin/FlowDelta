extension ScriptReceiverFlow {
    mutating func consumeLoopSource(of loop: SyntaxNode, in context: Context) {
        guard hasAsyncIterators, loop.kind == "for_in_statement",
              loop.firstChild(fieldName: "operator")?.text == "of", let source = loop.firstChild(fieldName: "right")
        else { return }
        let value = callbackValue(of: source)
        guard value.iterator != nil else { return }
        var replay = ScriptInvocationEffects(flow: self, node: source)
        var state = ScriptInvocationEffects.State(values: [:])
        replay.escapeIteratorArguments([value], at: loop.id, state: &state)
        publishCallbackWrites(Array(state.writes), definite: [], after: source, in: context)
    }
}

extension ScriptInvocationEffects {
    /// Code with no known replay may advance an iterator any number of times.
    mutating func escapeIteratorArguments(_ arguments: [ScriptCallbackValue], at site: StableID, state: inout State) {
        let references = Set(arguments.flatMap { argument -> [ScriptIteratorFact.Reference] in
            guard case let .references(references, _) = argument.iterator else { return [] }
            return Array(references)
        })
        for reference in references.sorted(by: { $0.identity < $1.identity }) {
            guard let body = flow.callableNodes[reference.callable]?.firstChild(fieldName: "body") else { continue }
            let location = flow.iteratorLocation(reference)
            let progress = iteratorProgress(at: location, state: state)
            if case .complete = progress {
                continue
            }
            var possible = restoringIterator(progress.frame, to: state)
            widen([body], state: &possible)
            let added = possible.writes.subtracting(state.writes).filter {
                !body.range.utf16Range.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow
                    .isIteratorLocation($0.location)
            }
            // Join with the path on which the iterator stays untouched.
            state = joined([state, removingScope(body.range.utf16Range, from: possible)])
            recordIterator(
                .progress(.uncertain(progress.frame, progress.deferred.union(added))),
                at: location,
                site: site,
                state: &state
            )
        }
    }

    mutating func controlIterator(
        _ receiver: ScriptCallbackValue?,
        method: String,
        at node: SyntaxNode,
        state: inout State,
        context: Context,
        otherwise: [Path]?
    ) -> Bool? {
        guard case let .references(iterators, definite) = receiver?.iterator else { return nil }
        flushThrows()
        let exact = definite && iterators.count == 1
        let capturing = context.capturing.contains(node.id)
        let awaited = !capturing && context.mode == .completion
            && (context.awaiting.contains(node.id) || flow.awaitedCalls.contains(node.id))
        let returning = context.returning.contains(node.id)
        var paths = exact ? [] : otherwise ?? [Path(exit: .normal, state: state)]
        for iterator in iterators.sorted(by: { $0.identity < $1.identity }) {
            guard let closure = flow.callableNodes[iterator.callable],
                  let body = closure.firstChild(fieldName: "body")
            else { continue }
            let location = flow.iteratorLocation(iterator)
            let isAsync = Self.isAsync(closure)
            let replay = IteratorReplay(
                body: body, location: location, site: node.id, canReplayPrefix: false, isAsync: isAsync
            )
            let progress = iteratorProgress(at: location, state: state)
            var nested = context
            if awaited || !isAsync {
                nested.mode = .completion
            }
            nested.isAsync = isAsync
            nested.iteratorReplay = true
            let outcomes = endIterator(
                replay, progress: progress, throwing: method == "throw", from: state, context: nested
            )
            if capturing {
                paths += outcomes.map { outcome in
                    isAsync ? capturedResult(of: outcome, at: node.id, isAsync: true)
                        : Self.capturedStep(outcome, at: node.id)
                }
            } else {
                paths += invocationPaths(outcomes, isAsync: isAsync, awaits: awaited, returnsResult: returning)
            }
        }
        return resume(paths, state: &state)
    }

    private mutating func endIterator(
        _ replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        throwing: Bool,
        from state: State,
        context: Context
    ) -> [Path] {
        var result = state
        switch progress {
        case .complete:
            return [Path(exit: throwing ? .thrown : .normal, state: result)]
        case let .ready(frame) where frame.statement == 0:
            publish(.complete(), replay: replay, state: &result)
            return [Path(exit: throwing ? .thrown : .normal, state: result)]
        default:
            break
        }
        var cleanup: [SyntaxNode] = []
        var pendingNodes = [replay.body]
        while let node = pendingNodes.popLast() {
            if ScriptReceiverFlow.callables.contains(node.kind) {
                continue
            }
            if node.kind == "finally_clause" || throwing && node.kind == "catch_clause" {
                cleanup.append(node)
            }
            pendingNodes += node.children.filter(\.isNamed)
        }
        if cleanup.isEmpty {
            if case var .pending(pending) = progress {
                if context.mode == .completion {
                    return drainClosing(pending, replay: replay, from: result, context: context, throwing: throwing)
                }
                pending.closing = true
                publish(.pending(pending), replay: replay, state: &result)
                return [Path(exit: throwing ? .thrown : .normal, state: result)]
            }
            if case .ready = progress {
                publish(.complete(), replay: replay, state: &result)
                return [Path(exit: throwing ? .thrown : .normal, state: result)]
            }
        }
        return widenIteratorCleanup(cleanup, replay: replay, progress: progress, throwing: throwing, from: result)
    }

    private mutating func widenIteratorCleanup(
        _ cleanup: [SyntaxNode],
        replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        throwing: Bool,
        from state: State
    ) -> [Path] {
        var result = restoringIterator(progress.frame, to: state)
        widen(cleanup, state: &result)
        let writes = result.writes.subtracting(state.writes).filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        }
        result = joined([state, removingScope(replay.scope, from: result)])
        // The active cleanup depends on the saved suspension. Summarize each region independently.
        let summaries = cleanup.map { ScriptIteratorPrefix(flow: flow, statements: [$0][...], isAsync: replay.isAsync) }
        let canYield = summaries.contains(where: \.mayYield)
        let canHandle = cleanup.contains { $0.kind == "catch_clause" }
        let canOverride = summaries.contains(where: \.mayReturn)
        var paths: [Path] = []
        if !throwing || canHandle || canOverride || canYield {
            var normal = result
            let next: ScriptIteratorFact.Progress = canYield
                ? .uncertain(progress.frame, progress.deferred.union(writes)) : .complete()
            publish(next, replay: replay, state: &normal)
            paths.append(Path(exit: .normal, state: normal))
        }
        if throwing || summaries.contains(where: \.mayThrow) {
            publish(.complete(), replay: replay, state: &result)
            paths.append(Path(exit: .thrown, state: result))
        }
        return paths
    }

    mutating func drainClosing(
        _ pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        from state: State,
        context: Context,
        throwing: Bool
    ) -> [Path] {
        guard let sequence = flow.iteratorSchedules[replay.body.id]?.statements, pending.site != nil || pending.canStart
        else {
            var possible = state
            for write in pending.deferred {
                applyWrite(write, definite: false, to: &possible)
            }
            var result = joined([state, possible])
            publish(.complete(), replay: replay, state: &result)
            return [Path(exit: throwing ? .thrown : .normal, state: result), Path(exit: .blocked, state: state)]
        }
        return drain(
            pending, advances: pending.queued, replay: replay, sequence: sequence, from: state, context: context
        ).map { path in
            guard path.exit != .blocked else { return path }
            var finished = path.state
            if case .complete = iteratorProgress(at: replay.location, state: finished) {
                // The old requests can still need their recorded settlement after the close.
            } else {
                publish(.complete(), replay: replay, state: &finished)
            }
            return Path(exit: throwing ? .thrown : .normal, state: finished)
        }
    }
}
