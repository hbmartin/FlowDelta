extension ScriptInvocationEffects {
    func iteratorRequest(
        for pending: ScriptIteratorFact.Pending, iterator: ScriptIteratorFact.Reference, active: Set<StableID>
    ) -> IteratorRequest? {
        guard let origin = pending.origin else { return nil }
        return IteratorRequest(iterator: iterator, origin: origin, number: pending.lastRequest, active: active)
    }

    mutating func enqueueIteratorControl(
        _ operation: ScriptIteratorFact.ControlRequest,
        iterator: ScriptIteratorFact.Reference,
        replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        from state: State,
        context: Context
    ) -> Path {
        var pending: ScriptIteratorFact.Pending
        if case let .pending(existing) = progress {
            pending = existing
        } else {
            let frame = progress.frame ?? .init(statement: 0, scope: replay.scope, state: state)
            pending = .init(frame: frame, site: nil, origin: replay.site, beforeTail: progress)
        }
        let retained = pending.tail.count < queueLimit(for: replay)
        if retained {
            pending.tail.append(.control(operation))
        }
        summarizeControl(operation, pending: &pending, replay: replay, from: state)
        var output = state
        recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &output)
        let request = retained ? iteratorRequest(for: pending, iterator: iterator, active: context.active) : nil
        let value = request.map(Settlement.iteratorRequest) ?? .unknown
        return rememberIteratorRequestValue(value, at: replay.site, from: output)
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
        let retained = next.tail.count < queueLimit(for: replay)
        next.enqueueAdvance(limit: queueLimit(for: replay))
        recordIterator(.progress(.pending(next)), at: replay.location, site: replay.site, state: &output)
        guard retained, let request = iteratorRequest(for: next, iterator: iterator, active: active) else {
            return [Path(exit: .returnedPromise(.unknown), state: output)]
        }
        if completing {
            return settleIteratorRequest(request, from: output)
        }
        return [Path(exit: .returnedPromise(.iteratorRequest(request)), state: output)]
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
        from state: State
    ) {
        var settlements: [Settlement] = []
        var throwing = true
        if case let .returning(argument) = operation {
            settlements = argument.filter { Self.isPending($0) }
            throwing = argument.contains { $0 != .fulfilled }
        }
        let cleanup: [SyntaxNode] = if pending.ordinaryRequests == 0, pending.tail.count == 1,
                                       let before = pending.beforeTail, isUnstartedOrComplete(before)
        {
            []
        } else {
            Self.iteratorCleanup(in: replay.body, throwing: throwing)
        }
        guard !cleanup.isEmpty || !settlements.isEmpty else { return }
        var later = restoringIterator(pending.frame, to: State(values: state.values))
        let effects = widenContinuationEffects(settlements, including: cleanup, state: &later)
        pending.delayed.append(effects.writes.filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        })
    }

    private func isUnstartedOrComplete(_ progress: ScriptIteratorFact.Progress) -> Bool {
        switch progress {
        case .complete: true
        case let .ready(frame): frame.statement == 0
        default: false
        }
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
        } else if let sequence, pending.site != nil || pending.canStart {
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
            let number = pending.firstRequest + pending.ordinaryRequests + index
            paths = mergedAdvances(paths, at: replay.location).flatMap { path in
                guard path.exit != .blocked else { return [path] }
                return executeQueuedRequest(operation, replay: replay, from: path.state, context: context)
                    .map { outcome in
                        var completed = outcome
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
        guard remaining > 0 || !tail.isEmpty else { return paths }
        return paths.map { path in
            guard path.exit != .blocked else { return path }
            let position = iteratorProgress(at: replay.location, state: path.state)
            var output = path
            let next = ScriptIteratorFact.Pending(
                frame: position.frame ?? pending.frame,
                site: nil,
                origin: request.origin,
                firstRequest: request.number + 1,
                canStart: remaining > 0,
                queued: max(0, remaining - 1),
                delayed: pending.delayed,
                tail: tail,
                beforeTail: remaining == 0 ? position : nil
            )
            if remaining > 0, case .complete = position {
                // Completed advances still settle in order before any remaining control requests.
                var completed = next
                completed.queued = 0
                completed.beforeTail = position
                completed.tail = Array(repeating: .advance, count: remaining) + tail
                publish(.pending(completed), replay: replay, state: &output.state)
            } else {
                publish(.pending(next), replay: replay, state: &output.state)
            }
            return output
        }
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
            let paths: [Path] = if case let .ready(frame) = progress,
                                   let sequence = flow.iteratorSchedules[replay.body.id]?.statements,
                                   consumeVisit()
            {
                runSegment(replay, sequence: sequence, frame: frame, from: state, context: context)
            } else {
                uncertainAdvance(replay, progress: progress, from: state, context: context, canEnter: false)
            }
            return invocationPaths(paths, isAsync: true, awaits: true, returnsResult: false)
        case .control(.throwing):
            return endIterator(replay, progress: progress, throwing: true, from: state)
        case let .control(.returning(settlements)):
            let outcomes = settlements.flatMap { settle($0, from: state) }
            return outcomes.flatMap { outcome in
                guard outcome.exit != .blocked else { return [outcome] }
                let position = iteratorProgress(at: replay.location, state: outcome.state)
                return endIterator(replay, progress: position, throwing: outcome.exit == .thrown, from: outcome.state)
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
            iteratorReplay: true
        )
        if !pending.tail.isEmpty {
            return settleOrderedRequests(request, pending: pending, replay: replay, from: state, context: context)
        }
        guard let sequence = flow.iteratorSchedules[body.id]?.statements, pending.site != nil || pending.canStart
        else {
            return widenUnsettledRequest(pending, request: request, at: location, from: state)
        }
        let paths = drain(
            pending, advances: advances, replay: replay, sequence: sequence, from: state, context: context,
            recording: request.iterator
        )
        let remaining = pending.queued - advances
        guard remaining > 0 else { return paths }
        return paths.map { path in
            guard case let .ready(frame) = iteratorProgress(at: location, state: path.state) else { return path }
            var output = path
            var next = ScriptIteratorFact.Pending(
                frame: frame,
                site: nil,
                origin: pending.origin,
                firstRequest: request.number + 1,
                canStart: true,
                queued: remaining - 1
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
        if pending.tail.isEmpty {
            recordIterator(
                .progress(.uncertain(pending.frame, [])), at: location, site: request.origin, state: &widened
            )
        }
        return settle(.unknown, from: widened)
    }
}
