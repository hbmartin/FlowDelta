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
                      let suspension = body.firstDescendant(kind: "await_expression"),
                      let operand = suspension.children.first(where: Self.isOperand),
                      !flow.isPermanentlyPending(operand)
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
        var returning = context
        let value = node.children.first(where: Self.isOperand)
        if context.mode != .synchronousPrefix, let value {
            returning.returning = Set(ScriptReceiverFlow.resultNodes(in: value).map(\.id))
        }
        if let value, !visit(value, state: &state, context: returning) {
            return false
        }
        stop(Path(exit: returnExit(for: value, in: state, mode: context.mode), state: state))
        return false
    }

    func returnExit(for value: SyntaxNode?, in state: State, mode: Mode) -> Exit {
        guard let value else { return .returned(.nullish) }
        if mode != .synchronousPrefix, mayBeThenable(value, in: state) {
            return .returnedPromise(.unknown)
        }
        return .returned(flow.callbackValue(of: value) { capture($0, in: state) }.truth)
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
        if context.resumingAt == node.range.start.utf16Offset {
            return true
        }
        guard let operand = node.children.first(where: Self.isOperand) else { return true }
        return visitAwaitOperand(operand, at: node, state: &state, context: context)
    }

    mutating func visitIteratorYield(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        visitAwaitOperand(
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
                offset: node.range.start.utf16Offset, mayReject: mayReject, adoption: adoption, isYield: isYield
            )
            stop(Path(exit: .suspended(site), state: state))
            return false
        }
        // The operand runs synchronously before the suspension lets detached work advance.
        applyDetachedWrites(to: &state)
        if let operand {
            recordUnhandledAwaitRejection(of: operand, state: &state)
        }
        return true
    }

    /// Calls and logical results settle the operand as part of their own replay.
    mutating func recordUnhandledAwaitRejection(of operand: SyntaxNode, state: inout State) {
        if let result = ScriptReceiverFlow.resultOperand(in: operand) {
            if result.kind == "call_expression" || result.kind == "binary_expression"
                && ["&&", "||", "??"].contains(result.firstChild(fieldName: "operator")?.kind)
            {
                return
            }
        }
        if mayBeThenable(operand, in: state) {
            recordPossibleThrow(in: &state)
        }
    }

    private func awaitSettlements(of node: SyntaxNode, in state: inout State) -> [Settlement] {
        operandResults(of: node, in: &state).map { result in
            switch result {
            case let .promise(settlement): settlement
            case .value: .fulfilled
            case .unknown: .unknown
            }
        }
    }

    private mutating func applyDetachedWrites(to state: inout State) {
        var detached = state.detached
        if flow.hasAsyncIterators {
            let tracked = state.values.keys.filter(ScriptReceiverFlow.isIteratorProgress)
            let locations = flow.iteratorProgressLocations.union(tracked)
            for location in locations {
                if case let .progress(progress) = capture(location, in: state)?.iterator {
                    detached.formUnion(progress.deferred)
                }
            }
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
                    return Path(exit: exit, state: path.state)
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
        case .continuation, .iteratorRequest, .unknown, .finalizing:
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
    static func statements(after offset: Int, in body: SyntaxNode) -> ArraySlice<SyntaxNode>? {
        let statements = body.children.filter(isOperand)
        for (index, statement) in statements.enumerated() {
            if statement.kind == "expression_statement",
               let expression = statement.children.first(where: isOperand),
               expression.kind == "await_expression", expression.range.start.utf16Offset == offset,
               expression.children.first(where: isOperand).flatMap(ScriptReceiverFlow.resultCall) == nil
            {
                return statements.dropFirst(index + 1)
            }
            if ["lexical_declaration", "variable_declaration"].contains(statement.kind) {
                let declarations = statement.children.filter { $0.kind == "variable_declarator" }
                if declarations.count == 1, let initializer = declarations.first?.firstChild(fieldName: "value"),
                   initializer.kind == "await_expression", initializer.range.start.utf16Offset == offset
                {
                    return statements.dropFirst(index)
                }
            }
        }
        return nil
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
