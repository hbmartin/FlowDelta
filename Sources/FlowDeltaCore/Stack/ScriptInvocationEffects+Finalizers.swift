extension ScriptInvocationEffects {
    struct FinalizerFrame: Hashable, Sendable {
        let body: SyntaxNode
        let site: Suspension
        let active: Set<StableID>

        var enclosing: [SyntaxNode] = []
        var priorExit: Exit = .normal

        func appending(_ node: SyntaxNode) -> Self {
            var frame = self
            frame.enclosing.append(node)
            return frame
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.body.id == rhs.body.id && lhs.site == rhs.site && lhs.active == rhs.active
                && lhs.enclosing.map(\.id) == rhs.enclosing.map(\.id) && lhs.priorExit == rhs.priorExit
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(body.id)
            hasher.combine(site)
            hasher.combine(active)
            hasher.combine(enclosing.map(\.id))
            hasher.combine(priorExit)
        }
    }

    enum Finalizer: Hashable, Sendable {
        case resuming(FinalizerFrame)
        case returning(Settlement, adopting: Bool)
        case returningValue
    }

    private enum PromiseRole: Hashable {
        case original, replacement
    }

    private enum Job {
        case promise(PromiseRole, Settlement)
        case finalizer(FinalizerFrame)
        case adopt(PromiseRole)
        case deliver(Exit)
        case caller(Exit)
    }

    private struct FinalizationQueue {
        private var ready: [Job] = []
        private var pending: [Job] = []
        private var finished: [PromiseRole: Exit] = [:]
        private var waitingOn: (PromiseRole, adopting: Bool)?
        private var selected: PromiseRole?
        private var callerExit: Exit?

        /// A selected promise can settle before the adoption job has scheduled delivery.
        var knownCallerExit: Exit? {
            callerExit ?? selected.flatMap { finished[$0] }
        }

        var remaining: [Job] {
            ready + pending
        }

        init(original: Settlement, finalizer: Finalizer) {
            start(original, as: .original)
            switch finalizer {
            case let .resuming(frame):
                append(.finalizer(frame))
            case let .returning(replacement, adopting):
                selected = .replacement
                start(replacement, as: .replacement)
                if adopting {
                    append(.adopt(.replacement))
                } else {
                    wait(for: .replacement, adopting: false)
                }
            case .returningValue:
                publish(.normal, adopting: false)
            }
        }

        mutating func append(_ job: Job) {
            pending.append(job)
        }

        mutating func next() -> Job? {
            if ready.isEmpty {
                ready = pending.reversed()
                pending.removeAll(keepingCapacity: true)
            }
            return ready.popLast()
        }

        mutating func start(_ promise: Settlement, as role: PromiseRole) {
            switch promise {
            case .fulfilled: finish(role, with: .normal)
            case .rejected: finish(role, with: .thrown)
            default: append(.promise(role, promise))
            }
        }

        mutating func wait(for role: PromiseRole, adopting: Bool) {
            waitingOn = (role, adopting)
            if let exit = finished[role] {
                publish(exit, adopting: adopting)
            }
        }

        mutating func finish(_ role: PromiseRole, with exit: Exit) {
            finished[role] = exit
            if let (waiting, adopting) = waitingOn, waiting == role {
                publish(exit, adopting: adopting)
            }
        }

        mutating func accept(_ exit: Exit, from role: PromiseRole) -> Bool {
            switch exit {
            case .normal, .thrown:
                finish(role, with: exit)
            case let .returnedPromise(next):
                start(next, as: role)
            case .blocked:
                break
            default:
                return false
            }
            return true
        }

        mutating func accept(_ exit: Exit, from frame: FinalizerFrame) -> Bool {
            switch exit {
            case .normal:
                selected = .original
                append(.adopt(.original))
            case .returned:
                publish(.normal, adopting: false)
            case .thrown:
                publish(.thrown, adopting: false)
            case let .returnedPromise(replacement):
                selected = .replacement
                start(replacement, as: .replacement)
                append(.adopt(.replacement))
            case let .suspended(site):
                append(.finalizer(FinalizerFrame(
                    body: frame.body,
                    site: site,
                    active: frame.active,
                    enclosing: frame.enclosing,
                    priorExit: frame.priorExit
                )))
            case .blocked:
                break
            default:
                return false
            }
            return true
        }

        mutating func publish(_ exit: Exit, adopting: Bool) {
            callerExit = exit
            append(adopting ? .deliver(exit) : .caller(exit))
        }
    }

    /// A returned promise and an awaited or replacing finalizer can have runnable jobs at the same time.
    /// Share captured writes between jobs and keep each suspended callable's lexical frame with its continuation.
    mutating func settleFinalization(_ original: Settlement, finalizer: Finalizer, from state: State) -> [Path] {
        var queue = FinalizationQueue(original: original, finalizer: finalizer)

        var current = state
        while let job = queue.next() {
            guard consumeVisit() else { return uncertainFinalization(job, queue: queue, state: current) }
            switch job {
            case let .caller(exit):
                let pending = queuedPromises(in: queue.remaining)
                if !pending.isEmpty {
                    var deferred = current
                    let writes = widenContinuations(pending, state: &deferred)
                    current.detached.formUnion(writes)
                }
                return [Path(exit: exit, state: current)]
            case let .deliver(exit):
                queue.append(.caller(exit))
            case let .adopt(role):
                queue.wait(for: role, adopting: true)
            case let .promise(role, promise):
                guard let path = advance(promise, from: current) else {
                    return uncertainFinalization(job, queue: queue, state: current)
                }
                current = path.state
                guard queue.accept(path.exit, from: role) else {
                    return uncertainFinalization(job, queue: queue, state: current)
                }
            case let .finalizer(frame):
                guard let (path, resumed) = advance(frame, from: current) else {
                    return uncertainFinalization(job, queue: queue, state: current)
                }
                current = path.state
                guard queue.accept(path.exit, from: resumed) else {
                    return uncertainFinalization(job, queue: queue, state: current)
                }
            }
        }
        return [Path(exit: .blocked, state: current)]
    }

    private mutating func advance(_ frame: FinalizerFrame, from state: State) -> (Path, FinalizerFrame)? {
        guard !frame.site.mayReject, let suffix = Self.statements(after: frame.site.offset, in: frame.body)
        else { return nil }
        let context = Context(active: frame.active, mode: .deferredPrefix, isAsync: true)
        let outcomes = resumeAfterAwait(frame.site, statements: suffix, from: state, context: context)
        guard outcomes.count == 1, var path = outcomes.first else { return nil }
        if case .suspended = path.exit {
            return (path, frame)
        }
        if path.exit == .blocked {
            return (path, frame)
        }
        if path.exit == .normal {
            path = Path(exit: frame.priorExit, state: path.state)
        }
        for (index, finalizer) in frame.enclosing.enumerated() {
            let checkpoint = stopCheckpoint()
            let fallsThrough = visit(finalizer, state: &path.state, context: context)
            let stops = takeStops(from: checkpoint)
            if fallsThrough, stops.isEmpty {
                continue
            }
            guard !fallsThrough, stops.count == 1, let next = stops.first else { return nil }
            if case let .suspended(site) = next.exit {
                let body = finalizer.children.first { $0.kind == "statement_block" } ?? finalizer
                return (next, FinalizerFrame(
                    body: body,
                    site: site,
                    active: frame.active,
                    enclosing: Array(frame.enclosing.dropFirst(index + 1)),
                    priorExit: path.exit
                ))
            }
            path = next
            if path.exit == .blocked {
                break
            }
        }
        return (path, frame)
    }

    private mutating func advance(_ promise: Settlement, from state: State) -> Path? {
        switch promise {
        case .fulfilled:
            return Path(exit: .normal, state: state)
        case .rejected:
            return Path(exit: .thrown, state: state)
        case .never:
            return Path(exit: .blocked, state: state)
        case .unknown, .finalizing, .iteratorRequest:
            return nil
        case let .scoped(scope, inner):
            guard var path = advance(inner, from: restoring(scope, to: state)) else { return nil }
            if case let .returnedPromise(next) = path.exit {
                path = Path(
                    exit: .returnedPromise(preservingScope(scope.range, in: next, from: path.state)),
                    state: path.state
                )
            }
            path.state = removingScope(scope.range, from: path.state)
            return path
        case let .continuation(site, callable, active):
            guard !site.mayReject, let closure = flow.callableNodes[callable],
                  let body = closure.firstChild(fieldName: "body"),
                  let suffix = Self.statements(after: site.offset, in: body)
            else { return nil }
            let context = Context(active: active, mode: .deferredPrefix, isAsync: true)
            let parentControls = controls
            controls = []
            let outcomes = resumeAfterAwait(site, statements: suffix, from: state, context: context)
            controls = parentControls
            guard outcomes.count == 1, let path = outcomes.first else { return nil }
            if case .returnedPromise = path.exit {
                // An additional adoption can enqueue work inside another promise's frame.
                return nil
            }
            let range = body.range.utf16Range
            let exit = if case .returned = path.exit {
                Exit.normal
            } else {
                deferredExit(path.exit, state: path.state, range: range, closure: closure, context: context)
            }
            return Path(exit: exit, state: removingScope(range, from: path.state))
        }
    }

    private mutating func uncertainFinalization(_ current: Job, queue: FinalizationQueue, state: State) -> [Path] {
        var widened = state
        let jobs = [current] + queue.remaining
        let promises = queuedPromises(in: jobs)
        let finalizerRoots = jobs.flatMap { job -> [SyntaxNode] in
            if case let .finalizer(frame) = job {
                return Self.possibleSuffix(of: frame.body, after: frame.site.offset) + frame.enclosing
            }
            return []
        }
        widenContinuations(promises, including: finalizerRoots, state: &widened)
        if let exit = queue.knownCallerExit {
            return [Path(exit: exit, state: widened)]
        }
        return [Path(exit: .normal, state: widened), Path(exit: .thrown, state: widened)]
    }

    private func queuedPromises(in jobs: [Job]) -> [Settlement] {
        jobs.compactMap { job in
            if case let .promise(_, promise) = job {
                return promise
            }
            return nil
        }
    }

    @discardableResult
    mutating func widenContinuations(
        _ promises: [Settlement], including otherRoots: [SyntaxNode] = [], state: inout State
    ) -> Set<Mutation> {
        widenContinuationEffects(promises, including: otherRoots, state: &state).writes
    }

    mutating func widenContinuationEffects(
        _ promises: [Settlement],
        including otherRoots: [SyntaxNode],
        state: inout State,
        transformCapture: ((Location, ScriptCallbackValue?) -> ScriptCallbackValue?)? = nil
    ) -> (writes: Set<Mutation>, reads: Set<Location>) {
        let scopes = promises.flatMap(Self.continuationScopes)
        var widened = state
        widened.writes.removeAll()
        for scope in scopes {
            widened.values.merge(scope.values) { $0.joined(with: $1) }
        }
        let roots = promises.flatMap { Self.continuationRoots($0, in: flow) } + otherRoots
        let reads = widen(roots, state: &widened, transformCapture: transformCapture).reads
        let values = widened.values.filter { location, _ in
            state.values[location] != nil || !scopes.contains { $0.range.contains(location.scope.lowerBound) }
        }
        let writes = widened.writes.filter { write in
            !scopes.contains { $0.range.contains(write.location.scope.lowerBound) }
        }
        if values != state.values || !writes.isEmpty {
            state.uninterrupted = false
            state.values = values
            state.writes.formUnion(writes)
            if observedTry != nil {
                for write in writes where receiverHint(at: write.location, in: state) != write.hint {
                    state.receiverHints[write.location] = .init()
                }
            }
        }
        return (writes, reads)
    }

    private static func continuationScopes(_ pending: Settlement) -> [DeferredScope] {
        switch pending {
        case let .scoped(scope, inner):
            return [scope] + continuationScopes(inner)
        case let .finalizing(original, finalizer):
            let originalScopes = continuationScopes(original)
            if case let .returning(replacement, _) = finalizer {
                return originalScopes + continuationScopes(replacement)
            }
            return originalScopes
        case .continuation, .iteratorRequest, .fulfilled, .rejected, .unknown, .never:
            return []
        }
    }

    static func continuationRoots(_ pending: Settlement, in flow: ScriptReceiverFlow) -> [SyntaxNode] {
        switch pending {
        case let .scoped(_, inner):
            return continuationRoots(inner, in: flow)
        case let .continuation(site, callable, _):
            guard let body = flow.callableNodes[callable]?.firstChild(fieldName: "body") else { return [] }
            return possibleSuffix(of: body, after: site.offset)
        case .iteratorRequest:
            // The iterator's own pending progress holds the request's deferred summary.
            return []
        case let .finalizing(original, finalizer):
            let roots = continuationRoots(original, in: flow)
            switch finalizer {
            case let .resuming(frame):
                return roots + possibleSuffix(of: frame.body, after: frame.site.offset) + frame.enclosing
            case let .returning(replacement, _): return roots + continuationRoots(replacement, in: flow)
            case .returningValue: return roots
            }
        case .fulfilled, .rejected, .unknown, .never:
            return []
        }
    }
}
