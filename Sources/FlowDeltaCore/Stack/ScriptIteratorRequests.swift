extension ScriptInvocationEffects {
    func iteratorRequest(
        for pending: ScriptIteratorFact.Pending, iterator: ScriptIteratorFact.Reference, active: Set<StableID>
    ) -> IteratorRequest? {
        guard let origin = pending.origin else { return nil }
        return IteratorRequest(iterator: iterator, origin: origin, number: pending.lastRequest, active: active)
    }

    /// Requests opened past this many keep no number. They settle as unknown, so loops that open queues converge.
    private static let maximumIteratorRequests = 16

    /// A new request queue at the replay's call site. Its numbers follow every request the iterator opened
    /// before, so an outcome stored for an earlier request from the same call site never answers one of these.
    func openQueue(
        _ pending: ScriptIteratorFact.Pending, replay: IteratorReplay, state: State
    ) -> ScriptIteratorFact.Pending {
        var opened = pending
        let first = nextIteratorRequest(at: replay.location, state: state)
        if first < Self.maximumIteratorRequests {
            opened.origin = replay.site
            opened.firstRequest = first
        } else {
            opened.origin = nil
        }
        return opened
    }

    func nextIteratorRequest(at location: Location, state: State) -> Int {
        if case let .nextRequest(number) = capture(flow.iteratorRequestCounterLocation(location), in: state)?.iterator {
            return number
        }
        return 0
    }

    mutating func enqueueIteratorControl(
        _ operation: ScriptIteratorFact.ControlRequest,
        iterator: ScriptIteratorFact.Reference,
        replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        from state: State,
        context: Context
    ) -> [Path] {
        if operation == .throwing, case let .ready(frame) = progress, frame.suspension?.isYield == true,
           !context.active.contains(iterator.callable), context.active.count < 16
        {
            let nested = Context(active: context.active.union([iterator.callable]), mode: context.mode)
            let paths = runProtectedIterator(replay, frame: frame, injected: .thrown, from: state, context: nested)
            return rememberStartedControl(paths, iterator: iterator, replay: replay, context: context)
        }
        var pending: ScriptIteratorFact.Pending
        if case let .pending(existing) = progress {
            pending = existing
        } else {
            let frame = progress.frame ?? .init(statement: 0, scope: replay.scope, state: state)
            pending = openQueue(.init(frame: frame, site: nil, beforeTail: progress), replay: replay, state: state)
        }
        let retained = !pending.hasOverflow && pending.tail.count < queueLimit(for: replay)
        if retained {
            pending.tail.append(.control(operation))
        }
        var output = state
        summarizeControl(operation, pending: &pending, replay: replay, state: &output, progress: progress)
        if retained {
            recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &output)
        } else {
            markIteratorOverflow(&pending, replay: replay, state: &output)
        }
        let request = retained ? iteratorRequest(for: pending, iterator: iterator, active: context.active) : nil
        let value = request.map(Settlement.iteratorRequest) ?? .unknown
        return [rememberIteratorRequestValue(value, at: replay.site, from: output)]
    }

    private mutating func rememberStartedControl(
        _ paths: [Path], iterator: ScriptIteratorFact.Reference, replay: IteratorReplay, context: Context
    ) -> [Path] {
        let pending = paths.contains { path in
            switch path.exit {
            case .suspended, .returnedPromise, .blocked: true
            default: false
            }
        }
        if !pending {
            return paths.map { path in
                var state = path.state
                if !exhausted {
                    publish(.complete(), replay: replay, state: &state)
                }
                let value: Settlement = exhausted ? .unknown : path.exit == .thrown ? .rejected : .fulfilled
                return rememberIteratorRequestValue(value, at: replay.site, from: state)
            }
        }

        var continuations: [ScriptIteratorFact.StartedControl] = []
        var delayed = ScriptIteratorDeferredWrites()
        for path in paths {
            if case let .suspended(site) = path.exit {
                let frame = protectedFrame(at: site, replay: replay, from: path.state)
                continuations.append(.suspended(frame))
                if !site.blocked {
                    var preview = ScriptIteratorFact.Pending(frame: frame, site: site)
                    lookAhead(&preview, sequence: nil, replay: replay, from: path.state, adoption: site.adoption)
                    delayed.append(preview.deferred)
                }
            } else {
                continuations.append(.finished(path.exit))
            }
        }
        // One request can complete on an early-throw path while remaining suspended on another.
        // Keep those alternatives attached to the same queue entry when the caller state joins.
        var state = joined(paths.map { removingScope(replay.scope, from: $0.state) })
        let frame = ScriptIteratorFact.Frame(statement: 0, scope: replay.scope, state: state)
        let request = openQueue(
            .init(
                frame: frame,
                site: nil,
                delayed: delayed,
                tail: [.startedControl(continuations)],
                beforeTail: .complete()
            ),
            replay: replay,
            state: state
        )
        publish(.pending(request), replay: replay, state: &state)
        let value = iteratorRequest(for: request, iterator: iterator, active: context.active)
            .map(Settlement.iteratorRequest) ?? .unknown
        return [rememberIteratorRequestValue(value, at: replay.site, from: state)]
    }

    mutating func enqueueAdvanceAfterControl(
        _ pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        from state: State,
        completing: Bool,
        iterator: ScriptIteratorFact.Reference,
        active: Set<StableID>
    ) -> [Path] {
        var next = pending
        var output = state
        let retained = !next.hasOverflow && next.tail.count < queueLimit(for: replay)
        if !retained {
            markIteratorOverflow(&next, replay: replay, state: &output)
            return completing
                ? settleOverflow(next, iterator: iterator, replay: replay, active: active, from: output)
                : [Path(exit: .returnedPromise(.unknown), state: output)]
        }
        next.enqueueAdvance(limit: queueLimit(for: replay))
        recordIterator(.progress(.pending(next)), at: replay.location, site: replay.site, state: &output)
        guard let request = iteratorRequest(for: next, iterator: iterator, active: active) else {
            return [Path(exit: .returnedPromise(.unknown), state: output)]
        }
        if completing {
            return settleIteratorRequest(request, from: output)
        }
        return [Path(exit: .returnedPromise(.iteratorRequest(request)), state: output)]
    }

    mutating func markIteratorOverflow(
        _ pending: inout ScriptIteratorFact.Pending, replay: IteratorReplay, state: inout State
    ) {
        if !pending.hasOverflow {
            var later = restoringIterator(pending.frame, to: State(values: state.values))
            widen([replay.body], state: &later)
            pending.delayed.append(later.writes.filter {
                !replay.scope.contains($0.location.scope.lowerBound)
                    && !ScriptReceiverFlow.isIteratorLocation($0.location)
            })
            pending.hasOverflow = true
        }
        recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &state)
    }

    mutating func settleOverflow(
        _ pending: ScriptIteratorFact.Pending,
        iterator: ScriptIteratorFact.Reference,
        replay: IteratorReplay,
        active: Set<StableID>,
        from state: State
    ) -> [Path] {
        guard let last = iteratorRequest(for: pending, iterator: iterator, active: active) else {
            let widened = widenOverflow(Path(exit: .normal, state: state), pending: pending, replay: replay)
            return settle(.unknown, from: widened.state)
        }
        return settleIteratorRequest(last, from: state).flatMap { path in
            path.exit == .blocked ? [path] : settle(.unknown, from: path.state)
        }
    }

    private mutating func widenOverflow(
        _ path: Path, pending: ScriptIteratorFact.Pending, replay: IteratorReplay
    ) -> Path {
        guard pending.hasOverflow, path.exit != .blocked else { return path }
        var output = path
        let progress = iteratorProgress(at: replay.location, state: path.state)
        if case .complete = progress {
            return path
        }
        for write in pending.deferred {
            applyWrite(write, definite: false, to: &output.state)
        }
        publish(.uncertain(progress.frame ?? pending.frame, pending.deferred), replay: replay, state: &output.state)
        return output
    }

    mutating func rememberAdvanceValue(
        _ path: Path, iterator: ScriptIteratorFact.Reference, replay: IteratorReplay, active: Set<StableID>
    ) -> Path {
        let settlement: Settlement
        switch path.exit {
        case let .returnedPromise(value):
            settlement = value
        case .thrown:
            settlement = .rejected
        case .normal, .suspended:
            switch iteratorProgress(at: replay.location, state: path.state) {
            case let .pending(pending):
                settlement = iteratorRequest(for: pending, iterator: iterator, active: active)
                    .map(Settlement.iteratorRequest) ?? .unknown
            case .ready, .complete:
                settlement = path.exit == .normal ? .fulfilled : .unknown
            case .uncertain:
                settlement = .unknown
            }
        default:
            return path
        }
        return rememberIteratorRequestValue(settlement, at: replay.site, from: path.state)
    }

    private mutating func rememberIteratorRequestValue(
        _ value: Settlement,
        at site: StableID,
        from state: State
    ) -> Path {
        var output = state
        let result = flow.iteratorResultLocation(site)
        applyWrite(
            Mutation(
                location: result,
                hint: .init(),
                callback: .init(truth: .truthy, settlements: [value]),
                site: site
            ),
            definite: true,
            to: &output
        )
        return Path(exit: .returnedPromise(value), state: output)
    }

    func queueLimit(for replay: IteratorReplay) -> Int {
        max(2, replay.body.children.count + 1)
    }

    private mutating func summarizeControl(
        _ operation: ScriptIteratorFact.ControlRequest,
        pending: inout ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        state: inout State,
        progress: ScriptIteratorFact.Progress
    ) {
        var settlements: [Settlement] = []
        var throwing = true
        if case let .returning(argument) = operation {
            guard argument.contains(where: { $0 != .never }) else { return }
            settlements = argument.filter { $0 != .never && Self.isPending($0) }
            throwing = argument.contains { $0 != .fulfilled && $0 != .never }
        }
        let cleanup: [SyntaxNode] = if pending.ordinaryRequests == 0, pending.tail.count == 1,
                                       let before = pending.beforeTail, isUnstartedOrComplete(before, replay: replay)
        {
            []
        } else {
            Self.iteratorCleanup(in: replay.body, throwing: throwing)
        }
        guard !cleanup.isEmpty || !settlements.isEmpty else { return }
        var later = restoringIterator(pending.frame, to: State(values: state.values))
        if !settlements.isEmpty {
            widenContinuations(settlements, state: &later)
        }
        if !cleanup.isEmpty {
            let summary = iteratorCleanupSummary(cleanup, replay: replay)
            if summary.exhausted {
                widen(cleanup, state: &later)
            } else {
                widen(
                    summary.immediate + summary.deferred,
                    state: &later,
                    operationsOnly: true,
                    adopting: summary.adoptedSites,
                    delegating: summary.delegatedSites
                )
            }
            // A catch, or a `break` or `continue` out of a finalizer, resumes the original generator body.
            let resumes = throwing && cleanup.contains { $0.kind == "catch_clause" } || summary.mayJump
            if resumes {
                widen([replay.body], state: &later)
            }
            if operation == .throwing, mayBeIdle(progress) {
                // An idle generator runs the throw synchronously up to its next suspension.
                let resumed = resumes ? resumedPrefix(replay, progress: progress) : nil
                let immediate = summary.immediate + (resumed?.immediate ?? [])
                if !immediate.isEmpty {
                    var prefix = restoringIterator(progress.frame, to: state)
                    widen(
                        immediate,
                        state: &prefix,
                        operationsOnly: true,
                        synchronousOnly: true,
                        delegating: resumed?.delegatedSites ?? []
                    )
                    state = joined([state, removingScope(replay.scope, from: prefix)])
                }
            }
        }
        pending.delayed.append(later.writes.filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        })
    }

    /// Operations that run after any later `yield` resumes, normally or by throwing, until the next suspension.
    private func resumedPrefix(
        _ replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress
    ) -> ScriptIteratorPrefix? {
        let start = progress.frame?.statement ?? 0
        let statements = replay.body.children.filter(Self.isOperand)
        guard start < statements.count else { return nil }
        return ScriptIteratorPrefix(
            flow: flow,
            statements: statements[start...],
            isAsync: replay.isAsync,
            resumeAfter: statements[start].range.start.utf16Offset,
            resumeThrows: true,
            includeInitialPrefix: false
        )
    }

    private func mayBeIdle(_ progress: ScriptIteratorFact.Progress) -> Bool {
        switch progress {
        case .uncertain: true
        case let .pending(pending): pending.mayHaveSettled
        case .ready, .complete: false
        }
    }

    private func isUnstartedOrComplete(_ progress: ScriptIteratorFact.Progress, replay: IteratorReplay) -> Bool {
        progress.isUnstartedOrComplete(ordered: flow.iteratorSchedules[replay.body.id]?.statements != nil)
    }

    mutating func settleOrderedRequests(
        _ request: IteratorRequest,
        pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        from state: State,
        context: Context
    ) -> [Path] {
        let distance = request.number - pending.firstRequest
        let advances = min(distance + 1, pending.ordinaryRequests)
        let sequence = flow.iteratorSchedules[replay.body.id]?.statements
        var paths: [Path]
        if let before = pending.beforeTail {
            var starting = state
            starting.values[replay.location] = .init(truth: .truthy, iterator: .progress(before))
            paths = [Path(exit: .normal, state: starting)]
        } else if sequence != nil || supportsProtectedResume(replay), pending.site != nil || pending.canStart {
            paths = drain(
                pending,
                advances: advances - 1,
                replay: replay,
                sequence: sequence,
                from: state,
                context: context,
                recording: request.iterator
            )
        } else {
            // We know the control is still behind the advances, but cannot replay their individual frames.
            var widened = restoringIterator(pending.frame, to: state)
            widen([replay.body], state: &widened)
            publish(.uncertain(pending.frame, []), replay: replay, state: &widened)
            paths = [.normal, .thrown, .blocked].map { Path(exit: $0, state: widened) }
        }

        let tailCount = max(0, distance + 1 - pending.ordinaryRequests)
        for (index, operation) in pending.tail.prefix(tailCount).enumerated() {
            if exhausted {
                return paths.flatMap { path in
                    path.exit == .blocked ? [path]
                        : widenUnsettledRequest(pending, request: request, at: replay.location, from: path.state)
                }
            }
            let number = pending.firstRequest + pending.ordinaryRequests + index
            paths = mergedAdvances(paths, at: replay.location).flatMap { path in
                guard path.exit != .blocked else { return [path] }
                return executeQueuedRequest(operation, replay: replay, from: path.state, context: context)
                    .map { outcome in
                        var completed = outcome
                        guard !exhausted else { return completed }
                        rememberIteratorOutcome(
                            &completed,
                            iterator: request.iterator,
                            origin: request.origin,
                            number: number,
                            at: replay.site
                        )
                        return completed
                    }
            }
        }
        let remaining = pending.ordinaryRequests - advances
        let tail = Array(pending.tail.dropFirst(tailCount))
        guard remaining > 0 || !tail.isEmpty else {
            return paths.map { widenOverflow($0, pending: pending, replay: replay) }
        }
        return paths.map { path in
            guard path.exit != .blocked else { return path }
            let position = Self.settledPosition(iteratorProgress(at: replay.location, state: path.state))
            var output = path
            var next = ScriptIteratorFact.Pending(
                frame: position.frame ?? pending.frame,
                site: nil,
                origin: request.origin,
                firstRequest: request.number + 1,
                canStart: remaining > 0,
                queued: max(0, remaining - 1),
                hasOverflow: pending.hasOverflow,
                delayed: pending.delayed,
                tail: tail,
                beforeTail: remaining == 0 ? position : nil
            )
            if remaining > 0, !position.isReady {
                // Only a known frame can start the remaining advances. Behind a finished or unknown
                // position they settle in order, each from the position the previous one leaves.
                next.canStart = false
                next.queued = 0
                next.beforeTail = position
                next.tail = Array(repeating: .advance, count: remaining) + tail
            }
            publish(.pending(next), replay: replay, state: &output.state)
            return output
        }
    }

    /// The position a settled request leaves. A queue position is never itself pending.
    private static func settledPosition(_ progress: ScriptIteratorFact.Progress) -> ScriptIteratorFact.Progress {
        guard case let .pending(pending) = progress else { return progress }
        return .uncertain(pending.frame, pending.deferred, mayBypassCleanup: progress.mayBypassCleanup)
    }

    private mutating func executeQueuedRequest(
        _ operation: ScriptIteratorFact.QueuedRequest,
        replay: IteratorReplay,
        from state: State,
        context: Context
    ) -> [Path] {
        let progress = iteratorProgress(at: replay.location, state: state)
        switch operation {
        case .advance:
            if case .complete = progress {
                return [Path(exit: .normal, state: state)]
            }
            let sequence = flow.iteratorSchedules[replay.body.id]?.statements
            let paths: [Path] = if case let .ready(frame) = progress,
                                   sequence != nil || supportsProtectedResume(replay), consumeVisit()
            {
                completeAdvance(replay, sequence: sequence, frame: frame, from: state, context: context)
            } else {
                uncertainAdvance(replay, progress: progress, from: state, context: context, canEnter: false)
            }
            return invocationPaths(paths, isAsync: true, awaits: true, returnsResult: false)
        case .control(.throwing):
            return endIterator(replay, progress: progress, throwing: true, from: state, context: context)
        case let .control(.returning(settlements)):
            let outcomes = settlements.flatMap { settle($0, from: state) }
            return outcomes.flatMap { outcome in
                guard outcome.exit != .blocked else { return [outcome] }
                let position = iteratorProgress(at: replay.location, state: outcome.state)
                return endIterator(
                    replay, progress: position, throwing: outcome.exit == .thrown, from: outcome.state, context: context
                )
            }
        case let .startedControl(continuations):
            return continuations.flatMap { continuation in
                switch continuation {
                case let .suspended(frame):
                    resumeProtectedRequest(frame, replay: replay, from: state, context: context)
                case let .finished(exit):
                    invocationPaths(
                        [Path(exit: exit, state: state)], isAsync: true, awaits: true, returnsResult: false
                    )
                }
            }
        }
    }

    mutating func rememberIteratorOutcome(
        _ path: inout Path, iterator: ScriptIteratorFact.Reference, origin: StableID, number: Int, at site: StableID
    ) {
        guard path.exit == .normal || path.exit == .thrown || path.exit == .blocked else { return }
        let request = IteratorRequest(iterator: iterator, origin: origin, number: number, active: [])
        recordIterator(
            .requestOutcome(path.exit), at: flow.iteratorRequestLocation(request), site: site, state: &path.state
        )
    }

    mutating func settleIteratorRequest(_ request: IteratorRequest, from state: State) -> [Path] {
        if case let .requestOutcome(exit) = capture(flow.iteratorRequestLocation(request), in: state)?.iterator {
            return [Path(exit: exit, state: state)]
        }
        let location = flow.iteratorLocation(request.iterator)
        let progress = iteratorProgress(at: location, state: state)
        if case let .complete(completion?) = progress, let exit = completion.outcome(for: request) {
            return [Path(exit: exit, state: state)]
        }
        guard case let .pending(pending) = progress, pending.origin == request.origin,
              let body = flow.callableNodes[request.iterator.callable]?.firstChild(fieldName: "body")
        else { return settle(.unknown, from: state) }
        let advances = request.number - pending.firstRequest
        guard (0 ..< pending.requestCount).contains(advances),
              !request.active.contains(request.iterator.callable), request.active.count < 16, consumeVisit()
        else {
            return widenUnsettledRequest(pending, request: request, at: location, from: state)
        }
        let replay = IteratorReplay(
            body: body, location: location, site: request.origin, canReplayPrefix: false, isAsync: true
        )
        let context = Context(
            active: request.active.union([request.iterator.callable]),
            mode: .completion,
            isAsync: true,
            iteratorReplay: true,
            replayingIterator: location
        )
        if !pending.tail.isEmpty {
            return settleOrderedRequests(request, pending: pending, replay: replay, from: state, context: context)
        }
        let sequence = flow.iteratorSchedules[body.id]?.statements
        guard sequence != nil || supportsProtectedResume(replay), pending.site != nil || pending.canStart else {
            return widenUnsettledRequest(pending, request: request, at: location, from: state)
        }
        let paths = drain(
            pending,
            advances: advances,
            replay: replay,
            sequence: sequence,
            from: state,
            context: context,
            recording: request.iterator
        )
        let remaining = pending.queued - advances
        guard remaining > 0 else {
            return paths.map { widenOverflow($0, pending: pending, replay: replay) }
        }
        return paths.map { path in
            guard case let .ready(frame) = iteratorProgress(at: location, state: path.state) else { return path }
            var output = path
            var next = ScriptIteratorFact.Pending(
                frame: frame,
                site: nil,
                origin: pending.origin,
                firstRequest: request.number + 1,
                canStart: true,
                queued: remaining - 1,
                hasOverflow: pending.hasOverflow,
                delayed: pending.hasOverflow ? pending.delayed : .init()
            )
            lookAhead(&next, sequence: sequence, replay: replay, from: path.state)
            publish(.pending(next), replay: replay, state: &output.state)
            return output
        }
    }

    private mutating func widenUnsettledRequest(
        _ pending: ScriptIteratorFact.Pending, request: IteratorRequest, at location: Location, from state: State
    ) -> [Path] {
        var widened = state
        for write in pending.deferred {
            applyWrite(write, definite: false, to: &widened)
        }
        // A queue drained only partly before the budget ran out may have lost its queued controls.
        recordIterator(.progress(.uncertain(pending.frame, [])), at: location, site: request.origin, state: &widened)
        return settle(.unknown, from: widened)
    }
}
