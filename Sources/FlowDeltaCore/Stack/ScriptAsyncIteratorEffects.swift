extension ScriptInvocationEffects {
    typealias IteratorStatement = ScriptIteratorSchedule.Statement

    struct IteratorRequest: Hashable, Sendable {
        let iterator: ScriptIteratorFact.Reference
        let origin: StableID
        let number: Int
        let active: Set<StableID>
    }

    mutating func recordIterators(
        createdBy closure: SyntaxNode, at node: SyntaxNode, context: Context, in outcomes: inout [Path]
    ) {
        guard Self.isGenerator(closure) else { return }
        let reference = ScriptIteratorFact.Reference(
            creation: node.id,
            callable: closure.id,
            callers: context.callSites
        )
        let location = flow.iteratorLocation(reference)
        for index in outcomes.indices {
            guard let frame = outcomes[index].state.iteratorFrame,
                  case .returned = outcomes[index].exit
            else { continue }
            // In a loop two allocations can share the same source site.
            let progress: ScriptIteratorFact.Progress = if case let .progress(prior) = capture(
                location,
                in: outcomes[index].state
            )?.iterator {
                .uncertain(prior.frame.map { $0.joined(with: frame) } ?? frame, prior.deferred)
            } else {
                .ready(frame)
            }
            recordIterator(.progress(progress), at: location, site: node.id, state: &outcomes[index].state)
            outcomes[index].returnedIterator = .references([reference], definite: true)
        }
    }

    mutating func recordIterator(
        _ fact: ScriptIteratorFact, at location: Location, site: StableID, state: inout State
    ) {
        applyWrite(
            Mutation(location: location, hint: .init(), callback: .init(truth: .truthy, iterator: fact), site: site),
            definite: false,
            to: &state
        )
    }

    /// `otherwise` holds the finished paths where the receiver is not one of its possible iterators.
    mutating func advanceIterator(
        _ receiver: ScriptCallbackValue?,
        at node: SyntaxNode,
        state: inout State,
        context: Context,
        otherwise: [Path]? = nil
    ) -> Bool? {
        guard case let .references(iterators, definite) = receiver?.iterator else { return nil }
        flushThrows()
        let capturing = context.capturing.contains(node.id)
        let awaited = !capturing && context.mode == .completion
            && (context.awaiting.contains(node.id) || flow.awaitedCalls.contains(node.id))
        let followed = !capturing && context.mode == .completion
            && context.returning.contains(node.id) && !context.hasFinalizer
        let completes = awaited || followed
        let only = definite && iterators.count == 1
        let others = only ? [] : otherwise ?? []
        var paths = only || otherwise != nil ? [] : [Path(exit: .normal, state: state)]
        for iterator in iterators.sorted(by: { $0.identity < $1.identity }) {
            guard let closure = flow.callableNodes[iterator.callable],
                  let body = closure.firstChild(fieldName: "body")
            else { continue }
            let location = flow.iteratorLocation(iterator)
            let progress = iteratorProgress(at: location, state: state)
            let canEnter = !context.active.contains(closure.id) && context.active.count < 16
            // A synchronous generator runs to its next yield before `.next()` returns.
            let isAsync = Self.isAsync(closure)
            let replay = IteratorReplay(
                body: body, location: location, site: node.id, canReplayPrefix: canEnter, isAsync: isAsync
            )
            var nested = Context(
                active: context.active.union([closure.id]),
                mode: completes || !isAsync ? .completion : .synchronousPrefix
            )
            nested.deferredScope = context.deferredScope
            nested.iteratorReplay = true
            nested.replayingIterator = location
            nested.isAsync = isAsync
            var outcomes = advance(
                replay,
                iterator: iterator,
                progress: progress,
                from: state,
                context: nested,
                requestActive: context.active,
                precise: only && canEnter
            )
            if isAsync, !completes {
                outcomes = outcomes.map {
                    rememberAdvanceValue($0, iterator: iterator, replay: replay, active: context.active)
                }
            }
            if capturing {
                paths += outcomes.map { outcome in
                    isAsync ? capturedResult(of: outcome, at: node.id, isAsync: true)
                        : Self.capturedStep(outcome, at: node.id)
                }
            } else {
                paths += invocationPaths(
                    outcomes, isAsync: isAsync, awaits: awaited, returnsResult: context.returning.contains(node.id)
                )
            }
        }
        return resume(paths + others, state: &state)
    }

    func iteratorProgress(at location: Location, state: State) -> ScriptIteratorFact.Progress {
        if case let .progress(progress) = capture(location, in: state)?.iterator {
            return progress
        }
        return .uncertain(nil, [])
    }

    private mutating func advance(
        _ replay: IteratorReplay,
        iterator: ScriptIteratorFact.Reference,
        progress: ScriptIteratorFact.Progress,
        from state: State,
        context: Context,
        requestActive: Set<StableID>,
        precise: Bool
    ) -> [Path] {
        if case .complete = progress {
            return [Path(exit: .normal, state: state)]
        }

        let sequence = precise ? flow.iteratorSchedules[replay.body.id]?.statements : nil
        let protectedResume = precise && supportsProtectedResume(replay)
        if case var .pending(pending) = progress {
            if !pending.tail.isEmpty {
                return enqueueAdvanceAfterControl(
                    pending,
                    replay: replay,
                    from: state,
                    completing: context.mode == .completion,
                    iterator: iterator,
                    active: requestActive
                )
            }
            if context.mode != .completion {
                let limit = sequence.map { $0.count + 1 } ?? queueLimit(for: replay)
                var queued = state
                guard !pending.hasOverflow, pending.queued < limit else {
                    markIteratorOverflow(&pending, replay: replay, state: &queued)
                    return [Path(exit: .returnedPromise(.unknown), state: queued)]
                }
                widenSettledResumes(pending, replay: replay, state: &queued)
                pending.queued += 1
                lookAhead(&pending, sequence: sequence, replay: replay, from: state)
                recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &queued)
                return [Path(exit: .normal, state: queued)]
            }
            if pending.hasOverflow {
                return settleOverflow(pending, iterator: iterator, replay: replay, active: requestActive, from: state)
            }
            if sequence != nil || protectedResume, pending.site != nil || pending.canStart {
                return drain(
                    pending,
                    advances: pending.queued + 1,
                    replay: replay,
                    sequence: sequence,
                    from: state,
                    context: context,
                    recording: iterator
                )
            }
        }

        if case let .ready(frame) = progress {
            if protectedResume || precise && frame.suspension != nil {
                let paths = runProtectedIterator(replay, frame: frame, from: state, context: context)
                if !replay.isAsync || context.mode == .completion {
                    return finishProtectedIterator(paths, replay: replay, context: context)
                }
                return paths.map { publishProtectedPrefix($0, replay: replay) }
            }
            if let sequence {
                return runSegment(replay, sequence: sequence, frame: frame, from: state, context: context)
            }
        }

        return uncertainAdvance(
            replay, progress: progress, from: state, context: context, canEnter: replay.canReplayPrefix
        )
    }

    /// Finish the current request, then deliver one segment to each queued request in order.
    mutating func drain(
        _ pending: ScriptIteratorFact.Pending,
        advances: Int,
        replay: IteratorReplay,
        sequence: [IteratorStatement]?,
        from state: State,
        context: Context,
        recording iterator: ScriptIteratorFact.Reference
    ) -> [Path] {
        var settling = state
        // While this request settles, common await handling must not apply its speculative summary.
        let waiting = ScriptCallbackValue(truth: .truthy, iterator: .progress(.ready(pending.frame)))
        settling.values[replay.location] = waiting
        var paths: [Path] = if pending.site != nil, pending.frame.suspension != nil {
            resumeProtectedRequest(pending.frame, replay: replay, from: settling, context: context)
        } else if let site = pending.site, let sequence {
            settleActive(site, pending: pending, replay: replay, sequence: sequence, from: settling, context: context)
        } else {
            completeAdvance(replay, sequence: sequence, frame: pending.frame, from: settling, context: context)
        }
        guard !exhausted else {
            return unresolvedDrain(paths, pending: pending, replay: replay, fallback: settling)
        }
        paths = settleAdvance(
            paths, number: pending.firstRequest, pending: pending, replay: replay, recording: iterator
        )
        var unresolved: [Path] = []
        for index in 0 ..< advances {
            let number = pending.firstRequest + index + 1
            var resolved: [Path] = []
            for path in mergedAdvances(paths, at: replay.location) {
                let outcomes = drainStep(path, replay: replay, sequence: sequence, context: context)
                if exhausted {
                    unresolved += unresolvedDrain(outcomes, pending: pending, replay: replay, fallback: path.state)
                } else {
                    resolved += settleAdvance(
                        outcomes, number: number, pending: pending, replay: replay, recording: iterator
                    )
                }
            }
            paths = resolved
            if paths.isEmpty {
                break
            }
        }
        return paths + unresolved
    }

    private mutating func drainStep(
        _ path: Path, replay: IteratorReplay, sequence: [IteratorStatement]?, context: Context
    ) -> [Path] {
        guard path.exit != .blocked, consumeVisit() else { return [path] }
        let progress = iteratorProgress(at: replay.location, state: path.state)
        switch progress {
        case let .ready(frame):
            return completeAdvance(replay, sequence: sequence, frame: frame, from: path.state, context: context)
        case .complete:
            // A rejection belongs to its own request. Later advances of a closed iterator are done.
            return [Path(exit: .normal, state: path.state)]
        default:
            return uncertainAdvance(replay, progress: progress, from: path.state, context: context, canEnter: false)
        }
    }

    private mutating func unresolvedDrain(
        _ paths: [Path], pending: ScriptIteratorFact.Pending, replay: IteratorReplay, fallback: State
    ) -> [Path] {
        let sources = paths.isEmpty ? [Path(exit: .normal, state: fallback)] : paths
        return sources.flatMap { path in
            if path.exit == .blocked {
                return [path]
            }
            var widened = path.state
            for write in pending.deferred {
                applyWrite(write, definite: false, to: &widened)
            }
            let frame = iteratorProgress(at: replay.location, state: widened).frame ?? pending.frame
            publish(.uncertain(frame, pending.deferred), replay: replay, state: &widened)
            return settle(.unknown, from: widened)
        }
    }

    private mutating func settleAdvance(
        _ paths: [Path],
        number: Int,
        pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        recording iterator: ScriptIteratorFact.Reference
    ) -> [Path] {
        invocationPaths(paths, isAsync: true, awaits: true, returnsResult: false).map { outcome in
            var path = outcome
            guard let origin = pending.origin, number <= pending.firstRequest + pending.queued,
                  path.exit == .normal || path.exit == .thrown || path.exit == .blocked
            else { return path }
            // Keep observed settlements independent of progress, which may widen at a caller join.
            rememberIteratorOutcome(&path, iterator: iterator, origin: origin, number: number, at: replay.site)
            guard case .complete(nil) = iteratorProgress(at: replay.location, state: path.state) else { return path }
            let completion = ScriptIteratorFact.Completion(
                origin: origin,
                terminalRequest: number,
                lastAdmitted: pending.firstRequest + pending.queued,
                exit: path.exit
            )
            recordIterator(
                .progress(.complete(completion)),
                at: replay.location,
                site: replay.site,
                state: &path.state
            )
            return path
        }
    }

    private mutating func settleActive(
        _ site: Suspension,
        pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        sequence: [IteratorStatement],
        from settling: State,
        context: Context
    ) -> [Path] {
        let adoption = site.adoption ?? [site.mayReject ? .unknown : .fulfilled]
        var paths: [Path] = []
        for settlement in adoption {
            for var settled in settle(settlement, from: settling) {
                if settled.exit == .thrown || settled.exit == .blocked {
                    recordIterator(
                        .progress(.complete()),
                        at: replay.location,
                        site: replay.site,
                        state: &settled.state
                    )
                    paths.append(settled)
                } else if site.isYield {
                    paths.append(settled)
                } else {
                    var resumed = context
                    resumed.resumingAt = site.offset
                    paths += runSegment(
                        replay, sequence: sequence, frame: pending.frame, from: settled.state, context: resumed
                    )
                }
            }
        }
        return paths
    }

    private enum IteratorPosition: Hashable {
        case ready(Int, Suspension?)
        case pending(StableID?, Int, Int, Int, Suspension?, canStart: Bool, hasOverflow: Bool)
        case complete(ScriptIteratorFact.Completion?)
        case uncertain(Int?)
        case orderedQueue(ScriptIteratorFact.Pending)

        init(_ progress: ScriptIteratorFact.Progress) {
            switch progress {
            case let .ready(frame): self = .ready(frame.statement, frame.suspension)
            case let .pending(pending) where !pending.tail.isEmpty:
                self = .orderedQueue(pending)
            case let .pending(pending):
                self = .pending(
                    pending.origin,
                    pending.firstRequest,
                    pending.queued,
                    pending.frame.statement,
                    pending.site,
                    canStart: pending.canStart,
                    hasOverflow: pending.hasOverflow
                )
            case let .complete(completion): self = .complete(completion)
            case let .uncertain(frame, _, _): self = .uncertain(frame?.statement)
            }
        }
    }

    private struct AdvancePath: Hashable {
        let exit: Exit
        let position: IteratorPosition
    }

    func mergedAdvances(_ paths: [Path], at location: Location) -> [Path] {
        var order: [AdvancePath] = []
        var groups: [AdvancePath: [State]] = [:]
        for path in paths {
            let key = AdvancePath(
                exit: path.exit,
                position: IteratorPosition(iteratorProgress(at: location, state: path.state))
            )
            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(path.state)
        }
        return order.map { Path(exit: $0.exit, state: joined(groups[$0] ?? [])) }
    }

    mutating func completeAdvance(
        _ replay: IteratorReplay,
        sequence: [IteratorStatement]?,
        frame: ScriptIteratorFact.Frame,
        from state: State,
        context: Context
    ) -> [Path] {
        if let sequence, frame.suspension == nil {
            return runSegment(replay, sequence: sequence, frame: frame, from: state, context: context)
        }
        let paths = runProtectedIterator(replay, frame: frame, from: state, context: context)
        return finishProtectedIterator(paths, replay: replay, context: context)
    }

    mutating func runSegment(
        _ replay: IteratorReplay,
        sequence: [IteratorStatement],
        frame: ScriptIteratorFact.Frame,
        from state: State,
        context: Context
    ) -> [Path] {
        let begin = stopCheckpoint()
        let callerControls = controls
        controls = []
        var result = restoringIterator(frame, to: state)
        var next = ScriptIteratorFact.Progress.complete()
        var fallsThrough = true
        for index in frame.statement ..< sequence.count {
            let statement = sequence[index]
            if !visit(statement.node, state: &result, context: context) {
                fallsThrough = false
                break
            }
            if statement.yield {
                next = .ready(.init(statement: index + 1, scope: replay.scope, state: result))
                break
            }
        }
        var paths = takeStops(from: begin)
        controls = callerControls
        if fallsThrough {
            paths.append(Path(exit: .normal, state: result))
        }
        for index in paths.indices {
            let progress = if case let .suspended(site) = paths[index].exit {
                pendingAdvance(site, replay: replay, sequence: sequence, from: paths[index].state)
            } else {
                paths[index].exit == .normal ? next : ScriptIteratorFact.Progress.complete()
            }
            publish(progress, replay: replay, state: &paths[index].state)
        }
        return paths
    }

    private mutating func pendingAdvance(
        _ site: Suspension, replay: IteratorReplay, sequence: [IteratorStatement]?, from state: State
    ) -> ScriptIteratorFact.Progress {
        if site.iteratorKind != nil, ScriptIteratorSchedule.canResumeProtectedSite(site, in: replay.body) {
            var pending = ScriptIteratorFact.Pending(
                frame: protectedFrame(at: site, replay: replay, from: state), site: site, origin: replay.site
            )
            if site.adoption != [.never] {
                lookAhead(&pending, sequence: nil, replay: replay, from: state, adoption: site.adoption)
            }
            return .pending(pending)
        }
        let position = Self.resumePosition(of: site, in: replay.body)
        let frame = ScriptIteratorFact.Frame(statement: position.resume, scope: replay.scope, state: state)
        let structurallyResumable = sequence.map { sequence in
            sequence.indices.contains(position.containing)
                && (site.isYield || Self.isStandaloneAwait(site, in: sequence[position.containing].node))
        } ?? false
        var pending = ScriptIteratorFact.Pending(
            frame: frame,
            site: structurallyResumable ? site : nil,
            origin: replay.site,
            yieldedAt: site.isYield ? site.offset : nil
        )
        lookAhead(&pending, sequence: sequence, replay: replay, from: state, adoption: site.adoption)
        return .pending(pending)
    }

    mutating func lookAhead(
        _ pending: inout ScriptIteratorFact.Pending,
        sequence: [IteratorStatement]?,
        replay: IteratorReplay,
        from state: State,
        adoption: [Settlement]? = nil
    ) {
        let store = flow.iteratorPreviews
        let (cursor, preview, reused) = store.start(
            pending,
            scheduled: sequence != nil && (pending.site != nil || pending.canStart),
            at: offset,
            through: captureOffset,
            sourceRevision: flow.iteratorSourceRevision,
            replayRevision: state.captureRevision
        )
        pending.preview = cursor
        let slice = previewSlice(pending, sequence: sequence, preview: preview, body: replay.body, reused: reused)
        let settlements = reused ? [] : adoption ?? pending.site?.adoption ?? []
        guard !slice.isEmpty || !settlements.isEmpty else { return }

        recordIteratorPreview(inspected: slice.count)
        var widened = restoringIterator(pending.frame, to: state)
        var joinedOverlay: [Location: ScriptCallbackValue] = [:]
        let effects = widenContinuationEffects(settlements, including: slice, state: &widened) { location, prior in
            if let joined = joinedOverlay[location] {
                return joined
            }
            guard let overlay = preview.overlay[location] else { return prior }
            let joined = store.joining(prior, with: overlay)
            joinedOverlay[location] = joined
            return joined
        }
        for location in effects.reads where pending.frame.values[location] == nil {
            preview.replayReads.insert(location)
            if state.values[location] == nil, preview.sourceReads.insert(location).inserted {
                preview.window.intersect(flow.captureWindow(at: location, from: offset, through: captureOffset))
            }
        }
        for write in effects.writes {
            if let value = widened.values[write.location] {
                preview.overlay[write.location] = value
            }
        }
        pending.delayed.append(effects.writes.filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
                && preview.observedWrites.insert($0).inserted
        })
    }

    mutating func uncertainAdvance(
        _ replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        from state: State,
        context: Context,
        canEnter: Bool
    ) -> [Path] {
        if context.mode == .completion {
            var widened = restoringIterator(progress.frame, to: state)
            widen([replay.body], state: &widened)
            widened.writes.formUnion(progress.deferred)
            var paths: [Path] = []
            if !replay.isAsync, canThrowOnAdvance(replay, progress: progress) {
                var thrown = widened
                publish(.complete(), replay: replay, state: &thrown)
                paths.append(Path(exit: .thrown, state: thrown))
            }
            publish(.uncertain(progress.frame, []), replay: replay, state: &widened)
            paths.append(Path(exit: .normal, state: widened))
            return paths
        }

        if !canEnter {
            // The synchronous prefix still runs during this call. Instance identity is not tracked,
            // so widening it is sound even when the generator is already active.
            var result = restoringIterator(progress.frame, to: state)
            widenIteratorPrefix(replay, progress: progress, state: &result)
            return [Path(exit: .normal, state: removingScope(replay.scope, from: result))]
        }

        // The ordinary visitor stops every reachable prefix at its own first suspension.
        let begin = stopCheckpoint()
        let callerControls = controls
        controls = []
        var prefix = restoringIterator(progress.frame, to: state)
        let continues = visit(replay.body, state: &prefix, context: context)
        var paths = takeStops(from: begin)
        controls = callerControls
        if continues {
            paths.append(Path(exit: .normal, state: prefix))
        }
        for index in paths.indices {
            let next = if case let .suspended(site) = paths[index].exit {
                pendingAdvance(site, replay: replay, sequence: nil, from: paths[index].state)
            } else {
                ScriptIteratorFact.Progress.complete()
            }
            publish(next, replay: replay, state: &paths[index].state)
        }
        if let other = otherResumes(replay, progress: progress, covering: 0, from: state) {
            paths.append(other)
        }
        return paths
    }

    mutating func widenIterators(
        _ receiver: ScriptCallbackValue?, at site: StableID, awaited: Bool, state: inout State
    ) {
        guard case let .references(iterators, definite) = receiver?.iterator else { return }
        var paths = !awaited && definite && iterators.count == 1 ? [] : [state]
        for iterator in iterators.sorted(by: { $0.identity < $1.identity }) {
            let location = flow.iteratorLocation(iterator)
            let progress = iteratorProgress(at: location, state: state)
            if case .complete = progress {
                continue
            }
            guard let closure = flow.callableNodes[iterator.callable],
                  let body = closure.firstChild(fieldName: "body")
            else { continue }
            let replay = IteratorReplay(
                body: body, location: location, site: site, canReplayPrefix: false, isAsync: Self.isAsync(closure)
            )
            var widened = restoringIterator(progress.frame, to: state)
            if awaited, case var .pending(pending) = progress, !pending.tail.isEmpty {
                let count = pending.tail.count
                pending.enqueueAdvance(limit: queueLimit(for: replay))
                recordIterator(.progress(.pending(pending)), at: location, site: site, state: &widened)
                if pending.tail.count > count,
                   let request = iteratorRequest(for: pending, iterator: iterator, active: [])
                {
                    paths += settleIteratorRequest(request, from: widened).map(\.state)
                } else {
                    paths.append(removingScope(body.range.utf16Range, from: widened))
                }
                continue
            }
            if awaited {
                widen([body], state: &widened)
                widened.writes.formUnion(progress.deferred)
                recordIterator(.progress(.uncertain(progress.frame, [])), at: location, site: site, state: &widened)
            } else {
                widenIteratorPrefix(replay, progress: progress, state: &widened)
            }
            paths.append(removingScope(body.range.utf16Range, from: widened))
        }
        if !paths.isEmpty {
            state = joined(paths)
        }
    }

    private mutating func widenIteratorPrefix(
        _ replay: IteratorReplay, progress: ScriptIteratorFact.Progress, state: inout State
    ) {
        let other = otherResumes(replay, progress: progress, covering: progress.frame?.statement ?? 0, from: state)
        defer {
            if let other {
                state = joined([state, other.state])
            }
        }
        if case var .pending(pending) = progress {
            if pending.tail.isEmpty {
                widenSettledResumes(pending, replay: replay, state: &state)
            }
            pending.enqueueAdvance(limit: queueLimit(for: replay))
            if pending.tail.isEmpty {
                lookAhead(&pending, sequence: nil, replay: replay, from: state)
            }
            recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &state)
            return
        }
        let statements = replay.body.children.filter(Self.isOperand).dropFirst(progress.frame?.statement ?? 0)
        let prefix = ScriptIteratorPrefix(flow: flow, statements: statements, isAsync: replay.isAsync)
        let adopted = widen(
            prefix.immediate,
            state: &state,
            operationsOnly: true,
            synchronousOnly: true,
            adopting: prefix.adoptedSites,
            delegating: prefix.delegatedSites
        ).adopted
        guard replay.isAsync, prefix.suspends || !adopted.isEmpty else {
            recordIterator(
                .progress(.uncertain(progress.frame, progress.deferred)),
                at: replay.location,
                site: replay.site,
                state: &state
            )
            return
        }
        var later = State(values: state.values)
        widen(prefix.deferred, state: &later, operationsOnly: true, delegating: prefix.delegatedSites)
        later.writes.formUnion(adopted)
        let deferred = progress.deferred.union(later.writes).filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        }
        let pending = ScriptIteratorFact.Pending(
            frame: .init(statement: statements.startIndex, scope: replay.scope, state: state),
            site: nil,
            origin: replay.site,
            delayed: .init(deferred)
        )
        recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &state)
    }

    mutating func publish(
        _ progress: ScriptIteratorFact.Progress, replay: IteratorReplay, state: inout State
    ) {
        recordIterator(.progress(progress), at: replay.location, site: replay.site, state: &state)
        state = removingScope(replay.scope, from: state)
    }
}
