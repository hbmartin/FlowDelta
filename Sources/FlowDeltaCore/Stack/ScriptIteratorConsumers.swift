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
            if progress.closesBeforeRunning(ordered: flow.iteratorSchedules[body.id]?.statements != nil) {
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
        otherwise: [Path]?,
        returnSettlements: [Settlement]? = nil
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
            var outcomes: [Path]
            if isAsync {
                let operation: ScriptIteratorFact.ControlRequest = method == "throw"
                    ? .throwing : .returning(returnSettlements ?? [.fulfilled])
                outcomes = enqueueIteratorControl(
                    operation, iterator: iterator, replay: replay, progress: progress, from: state, context: context
                )
            } else {
                // A generator cannot resume itself, for example from its own finalizer. Instance identity is not
                // tracked, so an active callable falls back to widening its cleanup.
                let canResume = !context.active.contains(iterator.callable) && context.active.count < 16
                var entered = Context(active: context.active.union([iterator.callable]), mode: context.mode)
                entered.deferredScope = context.deferredScope
                entered.callSites = context.callSites
                outcomes = endIterator(
                    replay,
                    progress: progress,
                    throwing: method == "throw",
                    from: state,
                    context: entered,
                    canResume: canResume
                )
                if !canResume {
                    // Re-entering a running generator throws a TypeError before its state changes.
                    outcomes.append(Path(exit: .thrown, state: state))
                }
            }
            if capturing {
                paths += outcomes.map { outcome in
                    isAsync ? capturedResult(of: outcome, at: node.id, isAsync: true)
                        : Self.capturedStep(outcome, at: node.id)
                }
            } else {
                let results = isAsync || !returning ? outcomes : outcomes.map(Self.iteratorResult)
                paths += invocationPaths(results, isAsync: isAsync, awaits: awaited, returnsResult: returning)
            }
        }
        return resume(paths, state: &state)
    }

    /// A synchronous iterator method that finishes returns a result object, which is always truthy.
    static func iteratorResult(_ path: Path) -> Path {
        switch path.exit {
        case .normal, .returned: Path(exit: .returned(.truthy), state: path.state)
        default: path
        }
    }

    mutating func endIterator(
        _ replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        throwing: Bool,
        from state: State,
        context: Context,
        canResume: Bool = true
    ) -> [Path] {
        var result = state
        let schedule = flow.iteratorSchedules[replay.body.id]
        switch progress {
        case .complete:
            return [Path(exit: throwing ? .thrown : .normal, state: result)]
        case let .ready(frame) where canResume && frame.suspension?.isYield == true:
            let paths = runProtectedIterator(
                replay, frame: frame, injected: throwing ? .thrown : .returned(.nullish), from: state, context: context
            )
            return finishProtectedIterator(paths, replay: replay, context: context)
        case .ready where progress.isUnstartedOrComplete(ordered: schedule?.statements != nil):
            // Unstarted, or paused at a top-level `yield` with no active cleanup.
            publish(.complete(), replay: replay, state: &result)
            return [Path(exit: throwing ? .thrown : .normal, state: result)]
        default:
            break
        }
        let cleanup = Self.iteratorCleanup(in: replay.body, throwing: throwing)
        if cleanup.isEmpty {
            publish(.complete(), replay: replay, state: &result)
            return [Path(exit: throwing ? .thrown : .normal, state: result)]
        }
        let outcomes = widenIteratorCleanup(
            cleanup,
            replay: replay,
            progress: progress,
            throwing: throwing,
            from: result
        )
        if progress.mayBypassCleanup || schedule?.mayPauseOutsideCleanup(throwing: throwing) != false {
            publish(.complete(), replay: replay, state: &result)
            return outcomes + [Path(exit: throwing ? .thrown : .normal, state: result)]
        }
        return outcomes
    }

    static func iteratorCleanup(in body: SyntaxNode, throwing: Bool) -> [SyntaxNode] {
        var cleanup: [SyntaxNode] = []
        var pending = [body]
        while let node = pending.popLast() {
            if ScriptReceiverFlow.callables.contains(node.kind) {
                continue
            }
            if node.kind == "finally_clause" || throwing && node.kind == "catch_clause" {
                cleanup.append(node)
            }
            pending += node.children.filter(\.isNamed)
        }
        return cleanup
    }

    mutating func iteratorCleanupSummary(_ cleanup: [SyntaxNode], replay: IteratorReplay) -> ScriptIteratorPrefix {
        let summary = ScriptIteratorPrefix(
            flow: flow, body: replay.body, cleanup: cleanup, isAsync: replay.isAsync, maximumTransfers: remainingVisits
        )
        consumeVisits(summary.exhausted ? remainingVisits + 1 : summary.cleanupVisits)
        return summary
    }

    private mutating func widenIteratorCleanup(
        _ cleanup: [SyntaxNode],
        replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        throwing: Bool,
        from state: State
    ) -> [Path] {
        let summary = iteratorCleanupSummary(cleanup, replay: replay)
        var result = restoringIterator(progress.frame, to: state)
        if summary.exhausted {
            widen(cleanup, state: &result)
        } else {
            widen(
                summary.immediate + summary.deferred,
                state: &result,
                operationsOnly: true,
                adopting: summary.adoptedSites,
                delegating: summary.delegatedSites
            )
        }
        // A catch, or a `break` or `continue` out of a finalizer, can resume the original generator body.
        let resumes = throwing && cleanup.contains { $0.kind == "catch_clause" } || summary.mayJump
        let cleanupWrites = result.writes.subtracting(state.writes).filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        }
        result = joined([state, removingScope(replay.scope, from: result)])
        var paths: [Path] = []
        if summary.exhausted || resumes || summary.mayReturn || summary.mayYield || !throwing && summary
            .mayFallThrough
        {
            var normal = result
            if resumes {
                var resumed = restoringIterator(progress.frame, to: result)
                widen([replay.body], state: &resumed)
                normal = joined([normal, removingScope(replay.scope, from: resumed)])
            }
            let next: ScriptIteratorFact.Progress = if summary.exhausted || resumes || summary.mayYield {
                .uncertain(
                    progress.frame,
                    progress.deferred.union(cleanupWrites),
                    mayBypassCleanup: progress.mayBypassCleanup
                )
            } else {
                .complete()
            }
            publish(next, replay: replay, state: &normal)
            paths.append(Path(exit: .normal, state: normal))
        }
        if throwing || summary.mayThrow || summary.exhausted || resumes {
            var rejected = result
            publish(
                summary.exhausted ? .uncertain(progress.frame, progress.deferred) : .complete(),
                replay: replay,
                state: &rejected
            )
            paths.append(Path(exit: .thrown, state: rejected))
        }
        if replay.isAsync, summary.mayBlock || summary.exhausted {
            paths.append(Path(exit: .blocked, state: result))
        }
        return paths
    }
}
