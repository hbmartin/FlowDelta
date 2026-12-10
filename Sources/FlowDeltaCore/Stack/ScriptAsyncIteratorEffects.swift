extension ScriptInvocationEffects {
    typealias IteratorStatement = ScriptIteratorSchedule.Statement

    struct IteratorRequest: Hashable, Sendable {
        let iterator: ScriptIteratorFact.Reference
        let origin: StableID
        let number: Int
        let active: Set<StableID>
    }

    mutating func recordIterators(createdBy closure: SyntaxNode, at node: SyntaxNode, in outcomes: inout [Path]) {
        guard Self.isAsync(closure), Self.isGenerator(closure) else { return }
        let reference = ScriptIteratorFact.Reference(creation: node.id, callable: closure.id)
        let location = flow.iteratorLocation(reference)
        for index in outcomes.indices {
            guard let frame = outcomes[index].state.iteratorFrame,
                  case .returned = outcomes[index].exit
            else { continue }
            // In a loop two allocations can share the same source site.
            let progress: ScriptIteratorFact.Progress = capture(location, in: outcomes[index].state) == nil
                ? .ready(frame) : .uncertain(frame, [])
            recordIterator(.progress(progress), at: location, site: node.id, state: &outcomes[index].state)
            recordIterator(
                .references([reference], definite: true),
                at: flow.iteratorResultLocation(node.id),
                site: node.id,
                state: &outcomes[index].state
            )
        }
    }

    private mutating func recordIterator(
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
        for iterator in iterators.sorted(by: { ($0.creation, $0.callable) < ($1.creation, $1.callable) }) {
            guard let closure = flow.callableNodes[iterator.callable],
                  let body = closure.firstChild(fieldName: "body")
            else { continue }
            let location = flow.iteratorLocation(iterator)
            let progress = iteratorProgress(at: location, state: state)
            let canEnter = !context.active.contains(closure.id) && context.active.count < 16
            let replay = IteratorReplay(body: body, location: location, site: node.id, canReplayPrefix: canEnter)
            var nested = Context(
                active: context.active.union([closure.id]), mode: completes ? .completion : .synchronousPrefix
            )
            nested.deferredScope = context.deferredScope
            nested.iteratorReplay = true
            nested.isAsync = true
            let outcomes = advance(
                replay, progress: progress, from: state, context: nested, precise: only && canEnter
            )
            paths += capturing ? outcomes
                .map { captureAdvance($0, iterator: iterator, replay: replay, context: context) }
                : outcomes
        }
        if capturing {
            return resume(paths + others, state: &state)
        }
        let normalized = invocationPaths(
            paths, isAsync: true, awaits: awaited, returnsResult: context.returning.contains(node.id)
        )
        return resume(normalized + others, state: &state)
    }

    private struct IteratorReplay {
        let body: SyntaxNode
        let location: Location
        let site: StableID
        let canReplayPrefix: Bool

        var scope: Range<Int> {
            body.range.utf16Range
        }
    }

    private func captureAdvance(
        _ path: Path, iterator: ScriptIteratorFact.Reference, replay: IteratorReplay, context: Context
    ) -> Path {
        guard path.exit == .normal || isSuspended(path.exit) else {
            return capturedResult(of: path, at: replay.site, isAsync: true)
        }
        let progress = iteratorProgress(at: replay.location, state: path.state)
        let settlement: Settlement = switch progress {
        case let .pending(pending):
            pending.origin.map { origin in
                .iteratorRequest(IteratorRequest(
                    iterator: iterator,
                    origin: origin,
                    number: pending.firstRequest + pending.queued,
                    active: context.active
                ))
            } ?? .unknown
        case .uncertain:
            .unknown
        case .ready, .complete:
            path.exit == .normal ? .fulfilled : .unknown
        }
        var output = path.state
        output.results[replay.site] = [.promise(settlement)]
        return Path(exit: .normal, state: output)
    }

    private func isSuspended(_ exit: Exit) -> Bool {
        if case .suspended = exit {
            return true
        }
        return false
    }

    private func iteratorProgress(at location: Location, state: State) -> ScriptIteratorFact.Progress {
        if case let .progress(progress) = capture(location, in: state)?.iterator {
            return progress
        }
        return .uncertain(nil, [])
    }

    private mutating func advance(
        _ replay: IteratorReplay,
        progress: ScriptIteratorFact.Progress,
        from state: State,
        context: Context,
        precise: Bool
    ) -> [Path] {
        if case .complete = progress {
            return [Path(exit: .normal, state: state)]
        }

        let sequence = precise ? flow.iteratorSchedules[replay.body.id]?.statements : nil
        if case var .pending(pending) = progress {
            if context.mode != .completion {
                var queued = state
                pending.queued = min(pending.queued + 1, (sequence?.count ?? 0) + 1)
                lookAhead(&pending, sequence: sequence, replay: replay, from: state)
                recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &queued)
                return [Path(exit: .normal, state: queued)]
            }
            if let sequence, pending.site != nil || pending.canStart {
                return drain(
                    pending,
                    advances: pending.queued + 1,
                    replay: replay,
                    sequence: sequence,
                    from: state,
                    context: context
                )
            }
        }

        if case let .ready(frame) = progress, let sequence {
            return runSegment(replay, sequence: sequence, frame: frame, from: state, context: context)
        }

        return uncertainAdvance(
            replay, progress: progress, from: state, context: context, canEnter: replay.canReplayPrefix
        )
    }

    /// Finish the current request, then deliver one segment to each queued request in order.
    private mutating func drain(
        _ pending: ScriptIteratorFact.Pending,
        advances: Int,
        replay: IteratorReplay,
        sequence: [IteratorStatement],
        from state: State,
        context: Context
    ) -> [Path] {
        var settling = state
        // While this request settles, common await handling must not apply its speculative summary.
        let waiting = ScriptCallbackValue(truth: .truthy, iterator: .progress(.ready(pending.frame)))
        settling.values[replay.location] = waiting
        var paths: [Path] = if let site = pending.site {
            settleActive(site, pending: pending, replay: replay, sequence: sequence, from: settling, context: context)
        } else {
            runSegment(replay, sequence: sequence, frame: pending.frame, from: settling, context: context)
        }
        paths = settleAdvance(paths, number: pending.firstRequest, pending: pending, replay: replay)
        for index in 0 ..< advances {
            paths = mergedAdvances(paths, at: replay.location).flatMap { path -> [Path] in
                guard path.exit != .blocked, consumeVisit() else { return [path] }
                let progress = iteratorProgress(at: replay.location, state: path.state)
                switch progress {
                case let .ready(frame):
                    return runSegment(replay, sequence: sequence, frame: frame, from: path.state, context: context)
                case .complete:
                    // A rejection belongs to the previous request. Subsequent next() calls return done.
                    return [Path(exit: .normal, state: path.state)]
                default:
                    return uncertainAdvance(
                        replay, progress: progress, from: path.state, context: context, canEnter: false
                    )
                }
            }
            paths = settleAdvance(paths, number: pending.firstRequest + index + 1, pending: pending, replay: replay)
            if exhausted {
                break
            }
        }
        return paths
    }

    private mutating func settleAdvance(
        _ paths: [Path], number: Int, pending: ScriptIteratorFact.Pending, replay: IteratorReplay
    ) -> [Path] {
        invocationPaths(paths, isAsync: true, awaits: true, returnsResult: false).map { path in
            guard let origin = pending.origin, number <= pending.firstRequest + pending.queued,
                  case .complete(nil) = iteratorProgress(at: replay.location, state: path.state),
                  path.exit == .normal || path.exit == .thrown || path.exit == .blocked
            else { return path }
            var settled = path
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
                state: &settled.state
            )
            return settled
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
        case ready(Int)
        case pending(StableID?, Int, Int, Int, Suspension?, canStart: Bool)
        case complete(ScriptIteratorFact.Completion?)
        case uncertain(Int?)

        init(_ progress: ScriptIteratorFact.Progress) {
            switch progress {
            case let .ready(frame): self = .ready(frame.statement)
            case let .pending(pending):
                self = .pending(
                    pending.origin,
                    pending.firstRequest,
                    pending.queued,
                    pending.frame.statement,
                    pending.site,
                    canStart: pending.canStart
                )
            case let .complete(completion): self = .complete(completion)
            case let .uncertain(frame, _): self = .uncertain(frame?.statement)
            }
        }
    }

    private struct AdvancePath: Hashable {
        let exit: Exit
        let position: IteratorPosition
    }

    private func mergedAdvances(_ paths: [Path], at location: Location) -> [Path] {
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

    mutating func settleIteratorRequest(_ request: IteratorRequest, from state: State) -> [Path] {
        let location = flow.iteratorLocation(request.iterator)
        let progress = iteratorProgress(at: location, state: state)
        if case let .complete(completion?) = progress, let exit = completion.outcome(for: request) {
            return [Path(exit: exit, state: state)]
        }
        guard case let .pending(pending) = progress, pending.origin == request.origin,
              let body = flow.callableNodes[request.iterator.callable]?.firstChild(fieldName: "body")
        else { return settle(.unknown, from: state) }
        let advances = request.number - pending.firstRequest
        guard (0 ... pending.queued).contains(advances),
              !request.active.contains(request.iterator.callable), request.active.count < 16, consumeVisit(),
              let sequence = flow.iteratorSchedules[body.id]?.statements, pending.site != nil || pending.canStart
        else {
            var widened = state
            for write in progress.deferred {
                applyWrite(write, definite: false, to: &widened)
            }
            // The request may have run any of the remaining body, so the saved position is stale.
            recordIterator(
                .progress(.uncertain(progress.frame, [])), at: location, site: request.origin, state: &widened
            )
            return settle(.unknown, from: widened)
        }
        let replay = IteratorReplay(body: body, location: location, site: request.origin, canReplayPrefix: false)
        let context = Context(
            active: request.active.union([request.iterator.callable]),
            mode: .completion,
            isAsync: true,
            iteratorReplay: true
        )
        let paths = drain(
            pending, advances: advances, replay: replay, sequence: sequence, from: state, context: context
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

    private mutating func runSegment(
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
        let position = Self.resumePosition(of: site, in: replay.body)
        let frame = ScriptIteratorFact.Frame(statement: position.resume, scope: replay.scope, state: state)
        let structurallyResumable = sequence.map { sequence in
            sequence.indices.contains(position.containing)
                && (site.isYield || Self.isStandaloneAwait(site, in: sequence[position.containing].node))
        } ?? false
        var pending = ScriptIteratorFact.Pending(
            frame: frame, site: structurallyResumable ? site : nil, origin: replay.site
        )
        lookAhead(&pending, sequence: sequence, replay: replay, from: state, adoption: site.adoption)
        return .pending(pending)
    }

    /// The top-level statement containing a suspension, and the one to resume in. Only a top-level `yield`
    /// statement finishes when it resumes; any other suspension resumes inside its own statement.
    static func resumePosition(of site: Suspension, in body: SyntaxNode) -> (containing: Int, resume: Int) {
        let statements = body.children.filter(isOperand)
        guard let index = statements.firstIndex(where: { $0.range.utf16Range.contains(site.offset) }) else {
            return (0, 0)
        }
        let statement = statements[index]
        let expression = statement.kind == "expression_statement"
            ? statement.children.first(where: isOperand) : nil
        let finishes = site.isYield && expression?.kind == "yield_expression"
            && expression?.range.start.utf16Offset == site.offset && expression?.children
            .contains { $0.kind == "*" } == false
        return (index, finishes ? index + 1 : index)
    }

    private static func isStandaloneAwait(_ site: Suspension, in statement: SyntaxNode) -> Bool {
        if statement.kind == "expression_statement", let expression = statement.children.first(where: isOperand) {
            return expression.kind == "await_expression" && expression.range.start.utf16Offset == site.offset
        }
        if ["lexical_declaration", "variable_declaration"].contains(statement.kind) {
            let declarations = statement.children.filter { $0.kind == "variable_declarator" }
            if declarations.count == 1, let initializer = declarations.first?.firstChild(fieldName: "value") {
                return initializer.kind == "await_expression" && initializer.range.start.utf16Offset == site.offset
            }
        }
        return false
    }

    private mutating func lookAhead(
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

    private mutating func uncertainAdvance(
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
            publish(.uncertain(progress.frame, []), replay: replay, state: &widened)
            return [Path(exit: .normal, state: widened)]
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
        return paths
    }

    mutating func widenIterators(
        _ receiver: ScriptCallbackValue?, at site: StableID, awaited: Bool, state: inout State
    ) {
        guard case let .references(iterators, definite) = receiver?.iterator else { return }
        var paths = !awaited && definite && iterators.count == 1 ? [] : [state]
        for iterator in iterators.sorted(by: { ($0.callable, $0.creation) < ($1.callable, $1.creation) }) {
            let location = flow.iteratorLocation(iterator)
            let progress = iteratorProgress(at: location, state: state)
            if case .complete = progress {
                continue
            }
            guard let body = flow.callableNodes[iterator.callable]?.firstChild(fieldName: "body") else { continue }
            var widened = restoringIterator(progress.frame, to: state)
            if awaited {
                widen([body], state: &widened)
                widened.writes.formUnion(progress.deferred)
                recordIterator(.progress(.uncertain(progress.frame, [])), at: location, site: site, state: &widened)
            } else {
                let replay = IteratorReplay(body: body, location: location, site: site, canReplayPrefix: false)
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
        if case var .pending(pending) = progress {
            pending.queued = min(pending.queued + 1, replay.body.children.count + 1)
            lookAhead(&pending, sequence: nil, replay: replay, from: state)
            recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &state)
            return
        }
        let statements = replay.body.children.filter(Self.isOperand).dropFirst(progress.frame?.statement ?? 0)
        let prefix = ScriptIteratorPrefix(flow: flow, statements: statements)
        let adopted = widen(
            prefix.immediate,
            state: &state,
            operationsOnly: true,
            synchronousOnly: true,
            adopting: prefix.adoptedSites
        ).adopted
        guard prefix.suspends || !adopted.isEmpty else {
            recordIterator(
                .progress(.uncertain(progress.frame, progress.deferred)),
                at: replay.location,
                site: replay.site,
                state: &state
            )
            return
        }
        var later = State(values: state.values)
        widen(prefix.deferred, state: &later, operationsOnly: true)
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

    private func restoringIterator(_ frame: ScriptIteratorFact.Frame?, to state: State) -> State {
        guard let frame else { return state }
        var result = state
        result.values.merge(frame.values) { _, local in local }
        result.receiverHints.merge(frame.hints) { _, local in local }
        result.initialized.formUnion(frame.initialized)
        result.maybeInitialized.formUnion(frame.maybeInitialized)
        return result
    }

    private mutating func publish(
        _ progress: ScriptIteratorFact.Progress, replay: IteratorReplay, state: inout State
    ) {
        recordIterator(.progress(progress), at: replay.location, site: replay.site, state: &state)
        state = removingScope(replay.scope, from: state)
    }
}
