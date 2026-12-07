extension ScriptInvocationEffects {
    func mayBeThenable(_ expression: SyntaxNode, in state: State) -> Bool {
        guard let value = ScriptReceiverFlow.resultOperand(in: expression) else { return true }
        switch value.kind {
        case "number", "string", "template_string", "true", "false", "null", "await_expression": return false
        default:
            let truth = flow.callbackValue(of: value) { capture($0, in: state) }.truth
            return truth != .nullish && truth != .falsy
        }
    }

    mutating func recordPossibleThrow(in state: inout State) {
        state.uninterrupted = false
        stops.append(Path(exit: .thrown, state: state))
    }

    mutating func visitReturn(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        var returning = context
        let value = node.children.first(where: Self.isOperand)
        if context.mode != .synchronousPrefix, let value {
            returning.resultCall = ScriptReceiverFlow.resultCall(in: value)?.id
        }
        if let value, !visit(value, state: &state, context: returning) {
            return false
        }
        let exit: Exit = if let value, context.mode != .synchronousPrefix, mayBeThenable(value, in: state) {
            .returnedPromise(.unknown)
        } else {
            .returned
        }
        stops.append(Path(exit: exit, state: state))
        return false
    }

    mutating func visitAwait(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard let operand = node.children.first(where: Self.isOperand) else { return true }
        guard visit(operand, state: &state, context: context) else { return false }
        let mayReject = mayBeThenable(operand, in: state)
        if context.mode != .completion {
            let site = Suspension(offset: node.range.start.utf16Offset, mayReject: mayReject)
            stops.append(Path(exit: .suspended(site), state: state))
            return false
        }
        // Known direct calls have already delivered their outcomes. Unknown invocations include a thrown path.
        if mayReject, ScriptReceiverFlow.resultCall(in: operand) == nil {
            recordPossibleThrow(in: &state)
        }
        return true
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
            return outcomes.flatMap { path in
                if case let .returnedPromise(settlement) = path.exit {
                    return settle(settlement, from: path.state)
                }
                return [path.exit == .returned ? Path(exit: .normal, state: path.state) : path]
            }
        }
        return outcomes.map { path in
            if returnsResult {
                switch path.exit {
                case .returnedPromise, .blocked, .jump:
                    return path
                case .thrown:
                    return isAsync ? Path(exit: .returnedPromise(.rejected), state: path.state) : path
                case .normal, .returned:
                    return Path(exit: .returned, state: path.state)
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
        let local = state.values.filter { range.contains($0.key.scope.lowerBound) }
        let initialized = state.initialized.filter { range.contains($0.scope.lowerBound) }
        if local.isEmpty, initialized.isEmpty {
            return .returnedPromise(settlement)
        }
        return .returnedPromise(.scoped(
            DeferredScope(range: range, values: local, initialized: initialized), settlement
        ))
    }

    static func isPending(_ settlement: Settlement) -> Bool {
        switch settlement {
        case .continuation, .unknown:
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
            var local = state
            local.values.merge(scope.values, uniquingKeysWith: { current, _ in current })
            local.initialized.formUnion(scope.initialized)
            return settle(pending, from: local).map { path in
                var result = path.state
                result.values = result.values.filter { !scope.range.contains($0.key.scope.lowerBound) }
                result.initialized = result.initialized.filter { !scope.range.contains($0.scope.lowerBound) }
                return Path(exit: path.exit, state: result)
            }
        case let .continuation(site, callable, active):
            guard let body = flow.callableNodes[callable]?.firstChild(fieldName: "body") else {
                return settle(.unknown, from: state)
            }
            if let suffix = Self.statements(after: site.offset, in: body) {
                let context = Context(active: active, mode: .completion)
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
        guard let index = statements.firstIndex(where: { statement in
            guard statement.kind == "expression_statement",
                  let expression = statement.children.first(where: isOperand)
            else { return false }
            return expression.kind == "await_expression" && expression.range.start.utf16Offset == offset
                && expression.children.first(where: isOperand).flatMap(ScriptReceiverFlow.resultCall) == nil
        }) else { return nil }
        return statements.dropFirst(index + 1)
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
        var output = state
        let checkpoint = stops.count
        let fallsThrough = statements.allSatisfy { visit($0, state: &output, context: context) }
        var paths = takeStops(from: checkpoint)
        if fallsThrough {
            paths.append(Path(exit: .normal, state: output))
        }
        if site.mayReject {
            paths.append(Path(exit: .thrown, state: state))
        }
        return paths
    }
}
