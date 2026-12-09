/// Iterator references travel with values. Progress belongs to the creation site so aliases share it.
enum ScriptIteratorFact: Hashable, Sendable {
    struct Reference: Hashable, Sendable {
        let creation: StableID
        let callable: StableID
    }

    struct Frame: Hashable, Sendable {
        let statement: Int
        let values: [ScriptReceiverFlow.Location: ScriptCallbackValue]
        let initialized: Set<ScriptReceiverFlow.Location>
        let maybeInitialized: Set<ScriptReceiverFlow.Location>
        private init(
            statement: Int,
            values: [ScriptReceiverFlow.Location: ScriptCallbackValue],
            initialized: Set<ScriptReceiverFlow.Location>,
            maybeInitialized: Set<ScriptReceiverFlow.Location>
        ) {
            self.statement = statement
            self.values = values
            self.initialized = initialized
            self.maybeInitialized = maybeInitialized
        }

        init(statement: Int, scope: Range<Int>, state: ScriptInvocationEffects.State) {
            self.statement = statement
            values = state.values.filter { scope.contains($0.key.scope.lowerBound) }
            initialized = state.initialized.filter { scope.contains($0.scope.lowerBound) }
            maybeInitialized = state.maybeInitialized.filter { scope.contains($0.scope.lowerBound) }
        }

        func joined(with other: Self) -> Self {
            var all = values.merging(other.values) { $0.joined(with: $1) }
            for location in all.keys where values[location] == nil || other.values[location] == nil {
                all[location] = all[location]?.joined(with: .init())
            }
            return Self(
                statement: min(statement, other.statement),
                values: all,
                initialized: initialized.intersection(other.initialized),
                maybeInitialized: maybeInitialized.union(other.maybeInitialized)
            )
        }
    }

    struct Pending: Hashable, Sendable {
        let frame: Frame
        let site: ScriptInvocationEffects.Suspension?
        var queued = 0
        var deferred: Set<ScriptReceiverFlow.Mutation> = []
    }

    enum Progress: Hashable, Sendable {
        case ready(Frame)
        case pending(Pending)
        case complete
        case uncertain(Frame?, Set<ScriptReceiverFlow.Mutation>)

        var frame: Frame? {
            switch self {
            case let .ready(frame), let .uncertain(frame?, _): frame
            case let .pending(pending): pending.frame
            case .complete, .uncertain(nil, _): nil
            }
        }

        var deferred: Set<ScriptReceiverFlow.Mutation> {
            switch self {
            case let .pending(pending): pending.deferred
            case let .uncertain(_, writes): writes
            case .ready, .complete: []
            }
        }

        func joined(with other: Self?) -> Self {
            if self == other {
                return self
            }
            switch (self, other) {
            case let (.ready(lhs), .ready(rhs)) where lhs.statement == rhs.statement:
                return .ready(lhs.joined(with: rhs))
            case let (.pending(lhs), .pending(rhs)):
                let sameRequest = lhs.site == rhs.site && lhs.frame.statement == rhs.frame.statement
                    && lhs.queued == rhs.queued
                return .pending(Pending(
                    frame: lhs.frame.joined(with: rhs.frame),
                    site: sameRequest ? lhs.site : nil,
                    queued: max(lhs.queued, rhs.queued),
                    deferred: lhs.deferred.union(rhs.deferred)
                ))
            default:
                break
            }
            let frame = frame.map { lhs in other?.frame.map { lhs.joined(with: $0) } ?? lhs } ?? other?.frame
            return .uncertain(frame, deferred.union(other?.deferred ?? []))
        }
    }

    case references(Set<Reference>, definite: Bool)
    case progress(Progress)

    static func joined(_ left: Self?, _ right: Self?) -> Self? {
        if left == right {
            return left
        }
        switch (left, right) {
        case let (.references(lhs, exactLHS), .references(rhs, exactRHS)):
            return .references(lhs.union(rhs), definite: exactLHS && exactRHS)
        case let (.references(references, _), nil), let (nil, .references(references, _)):
            return .references(references, definite: false)
        case let (.progress(lhs), .progress(rhs)):
            return .progress(lhs.joined(with: rhs))
        case let (.progress(progress), _), let (_, .progress(progress)):
            return .progress(progress.joined(with: nil))
        default:
            return nil
        }
    }
}

extension ScriptReceiverFlow {
    enum IteratorTryEvent {
        case begin(SyntaxNode)
        case enterHandler(SyntaxNode, SyntaxNode, Context)
        case leave(SyntaxNode, Context)
    }

    mutating func applyIteratorTry(_ event: IteratorTryEvent) {
        switch event {
        case let .begin(node):
            if hasAsyncIterators, node.text.contains("next") || node.text.contains("await") {
                var replay = ScriptInvocationEffects(flow: self, node: node, atEntry: true)
                iteratorTries[node.id] = replay.iteratorTryUpdates(for: node)
            }
        case let .enterHandler(node, handler, context):
            if let values = iteratorTries[node.id]?.handler {
                applyIteratorUpdates(values, at: handler.range.start.utf16Offset, in: context)
            }
        case let .leave(node, context):
            if let values = iteratorTries.removeValue(forKey: node.id)?.following {
                applyIteratorUpdates(values, at: node.range.end.utf16Offset, in: context)
            }
        }
    }

    private mutating func applyIteratorUpdates(
        _ values: [Location: ScriptCallbackValue], at offset: Int, in context: Context
    ) {
        for (location, value) in values {
            apply(location.name, hint: .init(), callback: value, from: offset, scope: location.scope, in: context)
        }
    }

    static func iteratorReceiver(in node: SyntaxNode) -> SyntaxNode? {
        guard let callee = node.firstChild(fieldName: "function"), callee.kind == "member_expression",
              callee.firstChild(fieldName: "property")?.text == "next"
        else { return nil }
        return callee.firstChild(fieldName: "object")
    }

    /// Iterator facts share the ordinary range and branch joins. These names cannot be written in source.
    private static let iteratorPrefix = "\0iterator:"
    private static let iteratorResultPrefix = iteratorPrefix + "result:"

    static func isIteratorLocation(_ location: Location) -> Bool {
        isIteratorBindingName(location.name)
    }

    static func isIteratorProgress(_ location: Location) -> Bool {
        isIteratorLocation(location) && !isIteratorResult(location)
    }

    static func isIteratorResult(_ location: Location) -> Bool {
        location.name.hasPrefix(iteratorResultPrefix)
    }

    static func isIteratorBindingName(_ name: String) -> Bool {
        name.hasPrefix(iteratorPrefix)
    }

    func iteratorLocation(_ reference: ScriptIteratorFact.Reference) -> Location {
        Location(
            name: Self.iteratorPrefix + reference.creation.rawValue + ":" + reference.callable.rawValue,
            scope: analysisScope
        )
    }

    func iteratorResultLocation(_ id: StableID) -> Location {
        Location(name: Self.iteratorResultPrefix + id.rawValue, scope: analysisScope)
    }
}

extension ScriptInvocationEffects {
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

    mutating func advanceIterator(
        _ receiver: ScriptCallbackValue?, at node: SyntaxNode, state: inout State, context: Context
    ) -> Bool? {
        guard case let .references(iterators, definite) = receiver?.iterator else { return nil }
        flushThrows()
        let awaited = context.mode == .completion
            && (context.awaiting.contains(node.id) || flow.awaitedCalls.contains(node.id))
        let followed = context.mode == .completion && context.returning.contains(node.id) && !context.hasFinalizer
        let completes = awaited || followed
        let only = definite && iterators.count == 1
        var paths = only ? [] : [Path(exit: .normal, state: state)]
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
            paths += advance(
                replay, progress: progress, from: state, context: nested, precise: only && canEnter
            )
        }
        let normalized = invocationPaths(
            paths, isAsync: true, awaits: awaited, returnsResult: context.returning.contains(node.id)
        )
        return resume(normalized, state: &state)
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

    private struct IteratorStatement {
        let node: SyntaxNode
        let yield: Bool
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

        let sequence = precise ? Self.iteratorStatements(in: replay.body) : nil
        if case var .pending(pending) = progress {
            if context.mode != .completion {
                var queued = state
                pending.queued = min(pending.queued + 1, (sequence?.count ?? 0) + 1)
                pending.deferred = lookAhead(pending, sequence: sequence, replay: replay, from: state)
                recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &queued)
                return [Path(exit: .normal, state: queued)]
            }
            if let sequence, let site = pending.site {
                return drain(pending, at: site, replay: replay, sequence: sequence, from: state, context: context)
            }
        }

        if case let .ready(frame) = progress, let sequence {
            return runSegment(replay, sequence: sequence, frame: frame, from: state, context: context)
        }

        return uncertainAdvance(
            replay, progress: progress, from: state, context: context, canEnter: replay.canReplayPrefix
        )
    }

    private static func iteratorStatements(in body: SyntaxNode) -> [IteratorStatement]? {
        var result: [IteratorStatement] = []
        for statement in body.children where isOperand(statement) {
            let yield = statement.kind == "expression_statement" ? statement.children.first(where: isOperand) : nil
            let boundary = yield?.kind == "yield_expression" && yield?.children.contains { $0.kind == "*" } == false
            var pending = [statement]
            while let part = pending.popLast() {
                if ScriptReceiverFlow.callables.contains(part.kind) {
                    continue
                }
                if part.kind == "yield_expression", !boundary || part.id != yield?.id {
                    return nil
                }
                pending.append(contentsOf: part.children.filter(isOperand))
            }
            result.append(IteratorStatement(node: statement, yield: boundary))
        }
        return result
    }

    /// Finish the current request, then deliver one segment to each queued request in order.
    private mutating func drain(
        _ pending: ScriptIteratorFact.Pending,
        at site: Suspension,
        replay: IteratorReplay,
        sequence: [IteratorStatement],
        from state: State,
        context: Context
    ) -> [Path] {
        var settling = state
        // While this request settles, common await handling must not apply its speculative summary.
        let waiting = ScriptCallbackValue(truth: .truthy, iterator: .progress(.ready(pending.frame)))
        settling.values[replay.location] = waiting
        let adoption = site.adoption ?? [site.mayReject ? .unknown : .fulfilled]
        var paths: [Path] = []
        for settlement in adoption {
            for var settled in settle(settlement, from: settling) {
                if settled.exit == .thrown {
                    recordIterator(.progress(.complete), at: replay.location, site: replay.site, state: &settled.state)
                    paths.append(settled)
                } else if site.isYield || settled.exit == .blocked {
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
        for _ in 0 ... pending.queued {
            paths = merged(paths).flatMap { path -> [Path] in
                if path.exit == .blocked {
                    return [path]
                }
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
            if exhausted {
                break
            }
        }
        return paths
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
        var next = ScriptIteratorFact.Progress.complete
        var current = frame.statement
        var fallsThrough = true
        for index in frame.statement ..< sequence.count {
            current = index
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
                pendingAdvance(site, statement: current, replay: replay, sequence: sequence, from: paths[index].state)
            } else {
                paths[index].exit == .normal ? next : ScriptIteratorFact.Progress.complete
            }
            publish(progress, replay: replay, state: &paths[index].state)
        }
        return paths
    }

    private mutating func pendingAdvance(
        _ site: Suspension, statement: Int, replay: IteratorReplay, sequence: [IteratorStatement]?, from state: State
    ) -> ScriptIteratorFact.Progress {
        let next = site.isYield ? statement + 1 : statement
        let frame = ScriptIteratorFact.Frame(statement: next, scope: replay.scope, state: state)
        let structurallyResumable = sequence.map {
            site.isYield || Self.isStandaloneAwait(site, in: $0[statement].node)
        } ?? false
        var pending = ScriptIteratorFact.Pending(frame: frame, site: structurallyResumable ? site : nil)
        pending.deferred = lookAhead(pending, sequence: sequence, replay: replay, from: state, adoption: site.adoption)
        return .pending(pending)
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
        _ pending: ScriptIteratorFact.Pending,
        sequence: [IteratorStatement]?,
        replay: IteratorReplay,
        from state: State,
        adoption: [Settlement]? = nil
    ) -> Set<Mutation> {
        var slice: [SyntaxNode] = []
        if let sequence, let site = pending.site {
            var requests = pending.queued + (site.isYield ? 0 : 1)
            for statement in sequence.dropFirst(pending.frame.statement) {
                if requests == 0 {
                    break
                }
                if statement.node.range.start.utf16Offset <= site.offset {
                    slice += Self.possibleSuffix(of: statement.node, after: site.offset)
                } else {
                    slice.append(statement.node)
                }
                if statement.yield {
                    requests -= 1
                }
            }
        } else {
            slice = [replay.body]
        }

        var preview = restoringIterator(pending.frame, to: state)
        preview.writes = []
        let settlements = adoption ?? pending.site?.adoption ?? []
        let writes = widenContinuations(settlements, including: slice, state: &preview)
        return pending.deferred.union(writes.filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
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
            let frame = progress.frame ?? .init(statement: 0, scope: replay.scope, state: state)
            var pending = ScriptIteratorFact.Pending(frame: frame, site: nil)
            pending.deferred = lookAhead(pending, sequence: nil, replay: replay, from: state)
            var result = state
            publish(.pending(pending), replay: replay, state: &result)
            return [Path(exit: .normal, state: result)]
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
                pendingAdvance(site, statement: 0, replay: replay, sequence: nil, from: paths[index].state)
            } else {
                ScriptIteratorFact.Progress.complete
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
            guard progress != .complete, let body = flow.callableNodes[iterator.callable]?.firstChild(fieldName: "body")
            else { continue }
            var widened = restoringIterator(progress.frame, to: state)
            if awaited {
                widen([body], state: &widened)
                widened.writes.formUnion(progress.deferred)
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
            pending.deferred = lookAhead(pending, sequence: nil, replay: replay, from: state)
            recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &state)
            return
        }
        let statements = replay.body.children.filter(Self.isOperand).dropFirst(progress.frame?.statement ?? 0)
        guard let boundary = statements.firstIndex(where: { Self.iteratorBoundary(in: $0) != nil }),
              let pause = Self.iteratorBoundary(in: statements[boundary])
        else {
            widen(Array(statements), state: &state)
            recordIterator(
                .progress(.uncertain(progress.frame, progress.deferred)),
                at: replay.location,
                site: replay.site,
                state: &state
            )
            return
        }
        // The suspension operand still runs synchronously. Only later statements are deferred.
        widen(Array(statements[..<boundary]) + pause.children.filter(Self.isOperand), state: &state)
        var deferred = progress.deferred
        if pause.kind == "await_expression" {
            let suffix = statements.suffix(from: boundary + 1)
            let end = suffix.firstIndex { Self.iteratorBoundary(in: $0)?.kind == "yield_expression" }
            var later = State(values: state.values)
            widen(Array(suffix[..<(end.map { $0 + 1 } ?? suffix.endIndex)]), state: &later)
            deferred.formUnion(later.writes)
        }
        let external = deferred.filter { !replay.scope.contains($0.location.scope.lowerBound) }
        let pending = ScriptIteratorFact.Pending(
            frame: .init(statement: boundary, scope: replay.scope, state: state), site: nil, deferred: external
        )
        recordIterator(.progress(.pending(pending)), at: replay.location, site: replay.site, state: &state)
    }

    private static func iteratorBoundary(in statement: SyntaxNode) -> SyntaxNode? {
        let expression: SyntaxNode?
        if statement.kind == "expression_statement" {
            expression = statement.children.first(where: isOperand)
        } else {
            let declarations = statement.children.filter { $0.kind == "variable_declarator" }
            expression = declarations.count == 1 ? declarations.first?.firstChild(fieldName: "value") : nil
        }
        guard let node = ScriptReceiverFlow.callbackOperand(expression),
              node.kind == "await_expression" || node.kind == "yield_expression"
        else { return nil }
        return node
    }

    private func restoringIterator(_ frame: ScriptIteratorFact.Frame?, to state: State) -> State {
        guard let frame else { return state }
        var result = state
        result.values.merge(frame.values) { _, local in local }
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
