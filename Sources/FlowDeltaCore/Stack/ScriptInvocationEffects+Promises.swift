extension ScriptInvocationEffects {
    func executorResult(_ path: Path) -> Path {
        switch path.exit {
        case .returned, .suspended, .returnedPromise, .thrown:
            Path(exit: .normal, state: path.state)
        default:
            path
        }
    }

    mutating func deferredWrites(from closures: [SyntaxNode]) -> Set<Mutation> {
        let roots = closures.filter { Self.isAsync($0) && !Self.isGenerator($0) }
            .compactMap { closure -> [SyntaxNode]? in
                guard let body = closure.firstChild(fieldName: "body"),
                      let suspension = ScriptReceiverFlow.firstSuspension(in: body),
                      suspension.kind != "await_expression"
                      || suspension.children.first(where: Self.isOperand).map(flow.isPermanentlyPending) == false
                else { return nil }
                return Self.possibleSuffix(of: body, after: suspension.range.start.utf16Offset)
            }
        guard !roots.isEmpty else { return [] }
        var state = State(values: [:])
        widen(roots.flatMap(\.self), state: &state)
        return state.writes
    }

    func mayBeThenable(_ expression: SyntaxNode, in state: State) -> Bool {
        guard let value = ScriptReceiverFlow.resultOperand(in: expression) else { return true }
        switch value.kind {
        case "unary_expression" where value.firstChild(fieldName: "operator")?.kind == "void": return false
        case "number", "string", "template_string", "true", "false", "null", "await_expression": return false
        default:
            let truth = flow.callbackValue(of: value) { capture($0, in: state) }.truth
            return truth != .nullish && truth != .falsy
        }
    }

    mutating func visitReturn(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        if context.iteratorReplay, context.isAsync, let operand = node.children.first(where: Self.isOperand) {
            return visitAsyncIteratorReturn(node, operand: operand, state: &state, context: context)
        }
        var returning = context
        let value = node.children.first(where: Self.isOperand)
        if context.mode != .synchronousPrefix, let value {
            returning.returning = Set(ScriptReceiverFlow.resultNodes(in: value).map(\.id))
        }
        if let value, !visit(value, state: &state, context: returning) {
            return false
        }
        let iterator = returnedIterator(value, in: state)
        for exit in returnExits(for: value, in: &state, mode: context.mode) {
            stop(Path(exit: exit, state: state, returnedIterator: iterator))
        }
        return false
    }

    func returnExits(for value: SyntaxNode?, in state: inout State, mode: Mode) -> [Exit] {
        guard let value else { return [.returned(.nullish)] }
        let callback = flow.callbackValue(of: value) { capture($0, in: state) }
        if mode != .synchronousPrefix, callback.settlements != nil {
            return operandResults(of: value, in: &state).map { result in
                switch result {
                case let .value(truth): .returned(truth)
                case let .promise(settlement): .returnedPromise(settlement)
                case .unknown: .returnedPromise(.unknown)
                }
            }
        }
        if mode != .synchronousPrefix, mayBeThenable(value, in: state) {
            return [.returnedPromise(.unknown)]
        }
        return [.returned(callback.truth)]
    }

    /// A synchronous iterator operation returns its result object unless the segment throws.
    static func capturedStep(_ path: Path, at site: StableID) -> Path {
        switch path.exit {
        case .thrown, .blocked, .jump:
            return path
        default:
            var output = path.state
            output.results[site] = [.value(.truthy)]
            return Path(exit: .normal, state: output)
        }
    }

    func capturedResult(of path: Path, at id: StableID, isAsync: Bool) -> Path {
        let result: OperandResult
        switch path.exit {
        case let .returnedPromise(settlement):
            result = isAsync || settlement != .unknown ? .promise(settlement) : .unknown
        case let .returned(truth):
            result = isAsync ? .promise(.fulfilled) : .value(truth)
        case .normal:
            result = isAsync ? .promise(.fulfilled) : .value(.nullish)
        case .thrown where isAsync:
            result = .promise(.rejected)
        default:
            return path
        }
        var state = path.state
        state.results[id] = [result]
        return Path(exit: .normal, state: state)
    }

    mutating func visitAwait(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        if let continues = injectIteratorResume(at: node, state: state, context: context) {
            return continues
        }
        if context.resumingAt == node.range.start.utf16Offset {
            return true
        }
        guard let operand = node.children.first(where: Self.isOperand) else { return true }
        return visitAwaitOperand(operand, at: node, state: &state, context: context)
    }

    /// A `for await` awaits its iterator before each step, including the one that finds the end.
    mutating func awaitIteratorStep(of loop: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard context.mode == .completion else {
            let site = Suspension(
                offset: loop.range.start.utf16Offset,
                mayReject: !ScriptReceiverFlow.isEmptyForAwait(loop),
                adoption: context
                    .iteratorReplay ? [ScriptReceiverFlow.isEmptyForAwait(loop) ? .fulfilled : .unknown] : nil,
                iteratorUnwind: context.iteratorUnwind,
                iteratorKind: context.iteratorReplay ? .loopStep : nil
            )
            stop(Path(exit: .suspended(site), state: state))
            return false
        }
        applyDetachedWrites(to: &state, excludingIterator: context.replayingIterator)
        if !ScriptReceiverFlow.isEmptyForAwait(loop) {
            recordPossibleThrow(in: &state)
        }
        return true
    }

    mutating func visitIteratorYield(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        if let continues = injectIteratorResume(at: node, state: state, context: context) {
            return continues
        }
        if !context.isAsync {
            // A synchronous generator hands the value back without awaiting it. Its segment ends at the yield.
            if let operand = node.children.first(where: Self.isOperand),
               !visit(operand, state: &state, context: context)
            {
                return false
            }
            if context.structuredIterator {
                let site = Suspension(
                    offset: node.range.start.utf16Offset,
                    mayReject: false,
                    isYield: true,
                    iteratorUnwind: context.iteratorUnwind
                )
                stop(Path(exit: .suspended(site), state: state))
                return false
            }
            return true
        }
        if context.mode != .completion, !ScriptReceiverFlow.delegatedCalls(of: node).isEmpty {
            // The delegate's synchronous prefix runs before the delegating generator can suspend.
            guard let operand = node.children.first(where: Self.isOperand),
                  visit(operand, state: &state, context: context)
            else { return false }
            widen([node], state: &state, synchronousOnly: true)
            let site = Suspension(
                offset: node.range.start.utf16Offset,
                mayReject: true,
                adoption: context.iteratorReplay ? [.unknown] : nil,
                isYield: true
            )
            stop(Path(exit: .suspended(site), state: state))
            return false
        }
        return visitAwaitOperand(
            node.children.first(where: Self.isOperand), at: node, state: &state, context: context, isYield: true
        )
    }

    private mutating func visitAwaitOperand(
        _ operand: SyntaxNode?,
        at node: SyntaxNode,
        state: inout State,
        context: Context,
        isYield: Bool = false
    ) -> Bool {
        var awaiting = context
        if let operand {
            let results = Set(ScriptReceiverFlow.resultNodes(in: operand).map(\.id))
            if context.mode == .completion {
                awaiting.awaiting = results
            } else if context.iteratorReplay {
                awaiting.capturing = results
            }
            guard visit(operand, state: &state, context: awaiting) else { return false }
        }
        let mayReject = operand.map { mayBeThenable($0, in: state) } ?? false
        if context.mode != .completion {
            let adoption = context.iteratorReplay
                ? operand.map { awaitSettlements(of: $0, in: &state) } ?? [.fulfilled] : nil
            let site = Suspension(
                offset: node.range.start.utf16Offset,
                mayReject: mayReject,
                adoption: adoption,
                isYield: isYield,
                blocked: context.structuredIterator && operand.map(flow.isPermanentlyPending) == true,
                iteratorUnwind: context.iteratorUnwind
            )
            stop(Path(exit: .suspended(site), state: state))
            return false
        }
        if let operand, let value = ScriptReceiverFlow.resultOperand(in: operand), value.kind == "identifier",
           flow.callbackValue(of: value, overriding: { capture($0, in: state) }).settlements != nil
        {
            let calls = awaitSettlements(of: operand, in: &state).map { Path(exit: .returnedPromise($0), state: state) }
            let paths = invocationPaths(calls, isAsync: true, awaits: true, returnsResult: false)
            guard resume(paths, state: &state) else { return false }
            applyDetachedWrites(to: &state)
            return true
        }
        // The operand runs synchronously before the suspension lets detached work advance.
        let changedDuringAwait = applyDetachedWrites(to: &state)
        if let operand {
            recordUnhandledAwaitRejection(of: operand, state: &state, afterDetachedEffects: changedDuringAwait)
        }
        return true
    }

    /// Calls and logical results settle the operand as part of their own replay. A logical result
    /// whose value can be a rejected promise records that rejection before detached work runs, so a
    /// catch also needs the state after detached effects, including progress of outstanding iterator requests.
    /// Awaited calls apply those effects themselves.
    mutating func recordUnhandledAwaitRejection(
        of operand: SyntaxNode, state: inout State, afterDetachedEffects changed: Bool = false
    ) {
        if let result = ScriptReceiverFlow.resultOperand(in: operand) {
            if result.kind == "call_expression" {
                return
            }
            if Self.isLogicalResult(result) {
                let leaves = Self.possibleResultLeaves(of: result)
                if changed, leaves.contains(where: { $0.kind != "call_expression" && mayBeThenable($0, in: state) }) {
                    recordPossibleThrow(in: &state)
                }
                return
            }
        }
        if mayBeThenable(operand, in: state) {
            recordPossibleThrow(in: &state)
        }
    }

    private static func isLogicalResult(_ node: SyntaxNode) -> Bool {
        node.kind == "binary_expression" && ["&&", "||", "??"].contains(node.firstChild(fieldName: "operator")?.kind)
    }

    /// The operands a logical or conditional expression can produce as its value, skipping literal short circuits.
    static func possibleResultLeaves(of expression: SyntaxNode) -> [SyntaxNode] {
        var pending = [expression]
        var leaves: [SyntaxNode] = []
        while let next = pending.popLast() {
            guard let value = ScriptReceiverFlow.resultOperand(in: next) else { continue }
            if value.kind == "ternary_expression" {
                let truth = ScriptIteratorPrefix.literalTruth(value.firstChild(fieldName: "condition"))
                if truth != false, let consequence = value.firstChild(fieldName: "consequence") {
                    pending.append(consequence)
                }
                if truth != true, let alternative = value.firstChild(fieldName: "alternative") {
                    pending.append(alternative)
                }
            } else if isLogicalResult(value), let operation = value.firstChild(fieldName: "operator")?.kind {
                let left = value.firstChild(fieldName: "left")
                let take = ScriptIteratorPrefix.takesRight(of: operation, left: left)
                // An `&&` that does not take its right operand yields a falsy value, never a promise.
                if take != true, operation != "&&", let left {
                    pending.append(left)
                }
                if take != false, let right = value.firstChild(fieldName: "right") {
                    pending.append(right)
                }
            } else {
                leaves.append(value)
            }
        }
        return leaves
    }

    func awaitSettlements(of node: SyntaxNode, in state: inout State) -> [Settlement] {
        operandResults(of: node, in: &state).map { result in
            switch result {
            case let .promise(settlement): settlement
            case .value: .fulfilled
            case .unknown: .unknown
            }
        }
    }

    /// Returns whether detached work wrote a value or advanced an outstanding iterator request.
    @discardableResult
    mutating func applyDetachedWrites(to state: inout State, excludingIterator: Location? = nil) -> Bool {
        var detached = state.detached
        var progressChanged = false
        if flow.hasAsyncIterators {
            let tracked = state.values.keys.filter(ScriptReceiverFlow.isIteratorProgress)
            var locations = flow.iteratorProgressLocations.union(tracked)
            if let excludingIterator {
                locations.remove(excludingIterator)
            }
            for location in locations {
                if case let .progress(progress) = capture(location, in: state)?.iterator {
                    detached.formUnion(progress.deferred)
                }
            }
            progressChanged = markRequestsMayHaveSettled(at: locations, state: &state)
        }
        for write in detached {
            let prior = capture(write.location, in: state) ?? ScriptCallbackValue()
            applyWrite(
                Mutation(
                    location: write.location,
                    hint: write.hint,
                    callback: prior.joined(with: write.callback),
                    site: write.site
                ),
                definite: false,
                to: &state
            )
        }
        return progressChanged || !detached.isEmpty
    }

    /// The caller crossed an await, so each outstanding request may have reached its next yield.
    private mutating func markRequestsMayHaveSettled(
        at locations: some Sequence<Location>, state: inout State
    ) -> Bool {
        var changed = false
        for location in locations {
            guard case var .progress(.pending(pending)) = capture(location, in: state)?.iterator,
                  !pending.mayHaveSettled
            else { continue }
            pending.mayHaveSettled = true
            let site = pending.origin ?? StableID(rawValue: location.name)
            recordIterator(.progress(.pending(pending)), at: location, site: site, state: &state)
            changed = true
        }
        return changed
    }

    func invocationMode(_ context: Context, awaits: Bool, returnsResult: Bool) -> Mode {
        if awaits || returnsResult && context.mode == .completion && !context.hasFinalizer {
            return .completion
        }
        return returnsResult ? .deferredPrefix : .synchronousPrefix
    }

    mutating func invocationPaths(
        _ outcomes: [Path], isAsync: Bool, awaits: Bool, returnsResult: Bool
    ) -> [Path] {
        if awaits {
            return outcomes.flatMap { awaitedPaths($0, isAsync: isAsync) }
        }
        return outcomes.map { path in
            if returnsResult {
                switch path.exit {
                case .returnedPromise, .blocked, .jump:
                    return path
                case .thrown:
                    return isAsync ? Path(exit: .returnedPromise(.rejected), state: path.state) : path
                case .normal, .returned:
                    let exit: Exit = isAsync ? .returnedPromise(.fulfilled)
                        : path.exit == .normal ? .returned(.nullish) : path.exit
                    return Path(exit: exit, state: path.state, returnedIterator: path.returnedIterator)
                case .suspended:
                    return Path(exit: .returnedPromise(.unknown), state: path.state)
                }
            }
            switch path.exit {
            case .returned, .returnedPromise, .suspended:
                return Path(exit: .normal, state: path.state)
            case .thrown where isAsync:
                return Path(exit: .normal, state: path.state)
            default:
                return path
            }
        }
    }

    private mutating func awaitedPaths(_ path: Path, isAsync: Bool) -> [Path] {
        if case let .returnedPromise(settlement) = path.exit {
            return settle(settlement, from: path.state).map { resumed in
                var resumed = resumed
                if resumed.exit == .thrown {
                    applyDetachedWrites(to: &resumed.state)
                }
                return resumed
            }
        }
        if path.exit == .thrown, isAsync {
            var path = path
            applyDetachedWrites(to: &path.state)
            return [path]
        }
        if case .returned = path.exit {
            return [Path(exit: .normal, state: path.state)]
        }
        return [path]
    }

    func deferredExit(
        _ exit: Exit, state: State, range: Range<Int>, closure: SyntaxNode, context: Context
    ) -> Exit {
        let settlement: Settlement
        switch exit {
        case let .returnedPromise(value):
            settlement = value
        case let .suspended(site) where context.mode == .deferredPrefix:
            settlement = .continuation(site, callable: closure.id, active: context.active.union([closure.id]))
        default:
            return exit
        }
        return .returnedPromise(preservingScope(range, in: settlement, from: state))
    }

    func preservingScope(_ range: Range<Int>, in settlement: Settlement, from state: State) -> Settlement {
        guard Self.isPending(settlement) else { return settlement }
        let values = state.values.filter { range.contains($0.key.scope.lowerBound) }
        let initialized = state.initialized.filter { range.contains($0.scope.lowerBound) }
        let maybeInitialized = state.maybeInitialized.filter { range.contains($0.scope.lowerBound) }
        if values.isEmpty, initialized.isEmpty, maybeInitialized.isEmpty {
            return settlement
        }
        return .scoped(
            DeferredScope(range: range, values: values, initialized: initialized, maybeInitialized: maybeInitialized),
            settlement
        )
    }

    func restoring(_ scope: DeferredScope, to state: State) -> State {
        var local = state
        local.values.merge(scope.values, uniquingKeysWith: { current, _ in current })
        local.initialized.formUnion(scope.initialized)
        local.maybeInitialized.formUnion(scope.maybeInitialized)
        return local
    }

    func removingScope(_ range: Range<Int>, from state: State) -> State {
        var result = state
        result.values = result.values.filter { !range.contains($0.key.scope.lowerBound) }
        result.receiverHints = result.receiverHints.filter { !range.contains($0.key.scope.lowerBound) }
        result.initialized = result.initialized.filter { !range.contains($0.scope.lowerBound) }
        result.maybeInitialized = result.maybeInitialized.filter { !range.contains($0.scope.lowerBound) }
        return result
    }

    static func isPending(_ settlement: Settlement) -> Bool {
        switch settlement {
        case .continuation, .iteratorRequest, .unknown, .finalizing, .never:
            true
        case let .scoped(_, pending):
            isPending(pending)
        case .fulfilled, .rejected:
            false
        }
    }

    mutating func settle(_ settlement: Settlement, from state: State) -> [Path] {
        switch settlement {
        case .fulfilled:
            return [Path(exit: .normal, state: state)]
        case .rejected:
            return [Path(exit: .thrown, state: state)]
        case .never:
            return [Path(exit: .blocked, state: state)]
        case .unknown:
            return [Path(exit: .normal, state: state), Path(exit: .thrown, state: state)]
        case let .scoped(scope, pending):
            return settle(pending, from: restoring(scope, to: state)).map {
                Path(exit: $0.exit, state: removingScope(scope.range, from: $0.state))
            }
        case let .finalizing(original, finalizer):
            return settleFinalization(original, finalizer: finalizer, from: state)
        case let .iteratorRequest(request):
            return settleIteratorRequest(request, from: state)
        case let .continuation(site, callable, active):
            guard let body = flow.callableNodes[callable]?.firstChild(fieldName: "body") else {
                return settle(.unknown, from: state)
            }
            if let suffix = Self.statements(after: site.offset, in: body) {
                let context = Context(active: active, mode: .completion, isAsync: true)
                let callerControls = controls
                controls = []
                let outcomes = resumeAfterAwait(site, statements: suffix, from: state, context: context)
                controls = callerControls
                return invocationPaths(outcomes, isAsync: true, awaits: true, returnsResult: false)
            }
            var deferred = state
            widen(Self.possibleSuffix(of: body, after: site.offset), state: &deferred)
            return settle(.unknown, from: deferred)
        }
    }

    /// A standalone await in a statement list has an ordered suffix. Complex suspended expressions
    /// require conservative effects from that position because their evaluation frame is unavailable.
    /// An awaited call has its own continuation, which resuming after the await would skip.
    static func statements(after offset: Int, in body: SyntaxNode) -> ArraySlice<SyntaxNode>? {
        let statements = body.children.filter(isOperand)
        for (index, statement) in statements.enumerated() {
            if statement.kind == "expression_statement",
               let expression = statement.children.first(where: isOperand),
               expression.kind == "await_expression", expression.range.start.utf16Offset == offset,
               !adoptsCall(expression)
            {
                return statements.dropFirst(index + 1)
            }
            if ["lexical_declaration", "variable_declaration"].contains(statement.kind) {
                let declarations = statement.children.filter { $0.kind == "variable_declarator" }
                if declarations.count == 1, let initializer = declarations.first?.firstChild(fieldName: "value"),
                   initializer.kind == "await_expression", initializer.range.start.utf16Offset == offset,
                   !adoptsCall(initializer)
                {
                    return statements.dropFirst(index)
                }
            }
        }
        return nil
    }

    private static func adoptsCall(_ suspension: SyntaxNode) -> Bool {
        guard let operand = suspension.children.first(where: isOperand) else { return false }
        return possibleResultLeaves(of: operand).contains { $0.kind == "call_expression" }
    }

    static func possibleSuffix(of body: SyntaxNode, after offset: Int) -> [SyntaxNode] {
        var pending = [body]
        var roots: [SyntaxNode] = []
        while let node = pending.popLast() {
            guard node.range.end.utf16Offset > offset else { continue }
            if node.range.start.utf16Offset < offset, node.kind == "statement_block" {
                pending.append(contentsOf: node.children.reversed().filter(isOperand))
            } else {
                // A statement crossing the suspension may still have an assignment or invocation to complete.
                roots.append(node)
            }
        }
        return roots
    }

    mutating func resumeAfterAwait(
        _ site: Suspension, statements: ArraySlice<SyntaxNode>, from state: State, context: Context
    ) -> [Path] {
        var entry = state
        applyDetachedWrites(to: &entry)
        var output = entry
        let checkpoint = stopCheckpoint()
        var resumed = context
        resumed.resumingAt = site.offset
        let fallsThrough = statements.allSatisfy { visit($0, state: &output, context: resumed) }
        var paths = takeStops(from: checkpoint)
        if fallsThrough {
            paths.append(Path(exit: .normal, state: output))
        }
        if site.mayReject {
            paths.append(Path(exit: .thrown, state: entry))
        }
        return paths
    }
}
