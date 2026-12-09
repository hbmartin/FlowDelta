extension ScriptInvocationEffects {
    mutating func visitInvocation(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let callee = node.firstChild(fieldName: "function")?.id
        let arguments = ScriptReceiverFlow.invocationArguments(in: node)
        let argumentIDs = Set(arguments.map(\.id))
        var passed = ScriptReceiverFlow.leadingArguments(in: node)
        var generatorArguments = passed.map {
            PatternValue(callback: $0, hint: ReceiverTypeHint(), presence: .defined)
        }
        let spread = arguments.contains { $0.kind == "spread_element" }
        var direct = ScriptCallbackValue()
        var targets: Set<StableID> = []
        for operand in ScriptReceiverFlow.invocationOperands(in: node) {
            let value: ScriptCallbackValue
            if !spread, argumentIDs.contains(operand.id),
               direct.targets.contains(where: { flow.callableNodes[$0].map(Self.isGenerator) == true })
            {
                guard let argument = evaluatePatternValue(operand, state: &state, context: context)
                else { return false }
                generatorArguments.append(argument)
                value = argument.callback
            } else {
                guard visit(operand, state: &state, context: context) else { return false }
                value = flow.callbackValue(of: operand) { capture($0, in: state) }
            }
            if operand.id == callee {
                direct = value
            }
            if argumentIDs.contains(operand.id) {
                passed.append(value)
            }
            if operand.fieldName != "constructor" {
                targets.formUnion(value.targets)
            }
        }
        let closures = targets.sorted().compactMap { flow.callableNodes[$0] }
        return invoke(
            node,
            closures: closures,
            direct: direct,
            arguments: spread ? nil : passed,
            generatorArguments: spread ? nil : generatorArguments,
            state: &state,
            context: context
        )
    }

    mutating func invoke(
        _ node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue,
        arguments: [ScriptCallbackValue]?,
        generatorArguments: [PatternValue]?,
        state: inout State,
        context: Context
    ) -> Bool {
        if let executor = flow.promiseExecutor(in: node, closures: closures) {
            flushThrows()
            let prefix = Context(active: context.active, mode: .synchronousPrefix)
            let outcomes = run(executor, parameters: [:], from: state, context: prefix)
            return resume(outcomes.map(executorResult), state: &state)
        }
        if flow.completesImmediately(node) {
            return true
        }
        flushThrows()
        let known = direct.targets.count == 1 && direct.truth == .truthy
            ? closures.first(where: { direct.targets.contains($0.id) }) : nil
        let captureResult = context.capturing.contains(node.id)
        let awaitsDirectly = context.awaiting.contains(node.id) || flow.awaitedCalls.contains(node.id)
        let followsResult = context.returning.contains(node.id)
        let awaited = context.mode == .completion && awaitsDirectly && !captureResult
        let beforeCall = state
        if let closure = known {
            let parameters = flow.callbackParameters(for: closure, arguments: arguments)
            let mode = captureResult ? .deferredPrefix
                : invocationMode(context, awaits: awaited, returnsResult: followsResult)
            var invocation = Context(active: context.active, mode: mode)
            invocation.deferredScope = context.deferredScope
            var outcomes = run(
                closure,
                parameters: parameters ?? [:],
                from: state,
                context: invocation,
                generatorArguments: Self.isGenerator(closure) ? generatorArguments : nil
            )
            let mayEscape = closures.count > 1 && flow.callbackParametersMayEscape(in: closure)
            let formalCount = flow.callbackFormals(in: closure).count
            let boundTargets = mayEscape || parameters == nil
                ? [] : Set((arguments ?? []).prefix(formalCount).flatMap(\.targets))
            let remaining = closures.filter { $0.id != closure.id && !boundTargets.contains($0.id) }
            if !remaining.isEmpty {
                let before = possibleStates(
                    for: remaining, direct: [], awaited: false, from: beforeCall, context: context
                )
                for index in outcomes.indices {
                    let outcome = outcomes[index].state
                    let after = possibleStates(
                        for: remaining, direct: [], awaited: false, from: outcome, context: context
                    )
                    outcomes[index].state = joined([outcome] + before + after)
                }
            }
            let async = Self.isAsync(closure) && !Self.isGenerator(closure)
            let paths = if captureResult {
                outcomes.map { capturedResult(of: $0, at: node.id, isAsync: async) }
            } else {
                invocationPaths(outcomes, isAsync: async, awaits: awaited, returnsResult: followsResult)
            }
            return resume(paths, state: &state) && !exhausted
        }

        if !closures.isEmpty {
            let completeDirect = awaited || followsResult && context.mode == .completion && !context.hasFinalizer
            state = joined(possibleStates(
                for: closures,
                direct: direct.targets,
                awaited: completeDirect,
                from: beforeCall,
                context: context,
                generatorArguments: generatorArguments
            ))
            if followsResult, !completeDirect {
                let pending = closures
                    .filter { direct.targets.contains($0.id) && Self.isAsync($0) && !Self.isGenerator($0) }
                widen(pending.compactMap { $0.firstChild(fieldName: "body") }, state: &state)
            }
        }
        recordPossibleThrow(in: &state)
        if captureResult {
            state.results[node.id] = [.unknown]
            state.detached.formUnion(deferredWrites(from: closures.filter { direct.targets.contains($0.id) }))
        }
        if followsResult {
            stop(Path(exit: .returnedPromise(.unknown), state: state))
            return false
        }
        return !exhausted
    }

    private mutating func possibleStates(
        for closures: [SyntaxNode],
        direct: Set<StableID>,
        awaited: Bool,
        from state: State,
        context: Context,
        generatorArguments: [PatternValue]? = nil
    ) -> [State] {
        var possible = state
        possible.uninterrupted = false
        var paths = [possible]
        for closure in closures {
            let completes = awaited && direct.contains(closure.id)
            var replay = Context(active: context.active, mode: completes ? .completion : .synchronousPrefix)
            replay.deferredScope = direct.contains(closure.id) ? context.deferredScope
                : closure.firstChild(fieldName: "body")?.range.utf16Range
            let actuals = direct.contains(closure.id) && Self.isGenerator(closure) ? generatorArguments : nil
            paths += run(closure, parameters: [:], from: possible, context: replay, generatorArguments: actuals)
                .map(\.state)
        }
        return paths
    }

    mutating func suppliedGeneratorArguments(
        to node: SyntaxNode, callbacks: [ScriptCallbackValue], state: inout State, context: Context
    ) -> [PatternValue] {
        let leading = ScriptReceiverFlow.leadingArguments(in: node)
        let synthetic = leading.map { PatternValue(callback: $0, hint: ReceiverTypeHint(), presence: .defined) }
        return synthetic + zip(ScriptReceiverFlow.invocationArguments(in: node), callbacks.dropFirst(leading.count))
            .map { operand, callback in
                var value = evaluatePatternValue(operand, state: &state, context: context, evaluating: false)
                    ?? argumentValue(operand, callback: callback)
                // The loop caller can supply a callback captured before later arguments changed its binding.
                if value.callback != callback, value.presence != .undefined {
                    value = argumentValue(operand, callback: callback)
                }
                return value
            }
    }
}
