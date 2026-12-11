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
        let returnArgument = ScriptReceiverFlow.iteratorMethod(in: node) == "return" ? arguments.first : nil
        var returnSettlements: [Settlement]?
        var direct = ScriptCallbackValue()
        let receiver = flow.hasAsyncIterators ? ScriptReceiverFlow.iteratorReceiver(in: node) : nil
        var iterator: ScriptCallbackValue?
        var targets: Set<StableID> = []
        for operand in ScriptReceiverFlow.invocationOperands(in: node) {
            if operand.id == callee, let receiver {
                guard visit(receiver, state: &state, context: context) else { return false }
                let value = flow.callbackValue(of: receiver) { capture($0, in: state) }
                iterator = value
                if case .references(_, definite: true) = value.iterator {
                    continue
                }
                recordPossibleThrow(in: &state)
                continue
            }
            let value: ScriptCallbackValue
            if operand.id == returnArgument?.id, case let .references(iterators, _) = iterator?.iterator,
               iterators.contains(where: { flow.callableNodes[$0.callable].map(Self.isAsync) == true })
            {
                var capturing = context
                let results = Set(ScriptReceiverFlow.resultNodes(in: operand).map(\.id))
                capturing.capturing.formUnion(results)
                capturing.awaiting.subtract(results)
                capturing.returning.subtract(results)
                guard visit(operand, state: &state, context: capturing) else { return false }
                returnSettlements = operand.kind == "spread_element" ? [.unknown] : awaitSettlements(
                    of: operand, in: &state
                )
                value = flow.callbackValue(of: operand) { capture($0, in: state) }
            } else if !spread, argumentIDs.contains(operand.id), flow.isGeneratorTarget(direct) {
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
        let operands = CallOperands(
            closures: targets.sorted().compactMap { flow.callableNodes[$0] },
            direct: direct,
            arguments: spread ? nil : passed,
            generatorArguments: spread ? nil : generatorArguments
        )
        return invokeOrAdvance(
            node,
            iterator: iterator,
            operands: operands,
            returnSettlements: returnSettlements,
            state: &state,
            context: context
        )
    }

    struct CallOperands {
        let closures: [SyntaxNode]
        let direct: ScriptCallbackValue
        let arguments: [ScriptCallbackValue]?
        let generatorArguments: [PatternValue]?
    }

    /// A `.next()` receiver that may be some other object can still run the callbacks it is passed.
    mutating func invokeOrAdvance(
        _ node: SyntaxNode,
        iterator: ScriptCallbackValue?,
        operands: CallOperands,
        returnSettlements: [Settlement]? = nil,
        state: inout State,
        context: Context
    ) -> Bool {
        var otherwise: [Path]?
        if case let .references(iterators, definite) = iterator?.iterator, !definite || iterators.count != 1,
           !operands.closures.isEmpty
        {
            var other = state
            let checkpoint = stopCheckpoint()
            let continues = invoke(node, operands: operands, state: &other, context: context)
            otherwise = takeStops(from: checkpoint) + (continues ? [Path(exit: .normal, state: other)] : [])
        }
        if let method = ScriptReceiverFlow.iteratorMethod(in: node), method != "next", iterator?.iterator != nil {
            let settlements = returnSettlements ?? (method == "return"
                ? ScriptReceiverFlow.invocationArguments(in: node).first.map { awaitSettlements(of: $0, in: &state) }
                : nil)
            if let controlled = controlIterator(
                iterator,
                method: method,
                at: node,
                state: &state,
                context: context,
                otherwise: otherwise,
                returnSettlements: settlements
            ) {
                return controlled
            }
        }
        if let advanced = advanceIterator(iterator, at: node, state: &state, context: context, otherwise: otherwise) {
            return advanced
        }
        if !operands.closures.contains(where: { operands.direct.targets.contains($0.id) })
            || operands.direct.targets.count != 1 || operands.direct.truth != .truthy
        {
            let arguments = operands.arguments ?? ScriptReceiverFlow.invocationArguments(in: node).map {
                flow.callbackValue(of: $0) { capture($0, in: state) }
            }
            escapeIteratorArguments(arguments, at: node.id, state: &state)
        }
        return invoke(node, operands: operands, state: &state, context: context)
    }

    private mutating func invoke(
        _ node: SyntaxNode, operands: CallOperands, state: inout State, context: Context
    ) -> Bool {
        invoke(
            node,
            closures: operands.closures,
            direct: operands.direct,
            arguments: operands.arguments,
            generatorArguments: operands.generatorArguments,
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
            return invokePromiseExecutor(executor, state: &state, context: context)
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
            if flow.hasAsyncIterators {
                invocation.callSites = context.callSites + [node.id]
            }
            var outcomes = run(
                closure,
                parameters: parameters ?? [:],
                from: state,
                context: invocation,
                generatorArguments: Self.isGenerator(closure) ? generatorArguments : nil
            )
            recordIterators(createdBy: closure, at: node, context: context, in: &outcomes)
            let resolves = !Self.isAsync(closure) || Self.isGenerator(closure) || awaitsDirectly || followsResult
            publishReturnedIterators(at: resolves ? node : nil, in: &outcomes)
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
                generatorArguments: generatorArguments,
                at: node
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
            stop(Path(
                exit: .returnedPromise(.unknown), state: state, returnedIterator: returnedIterator(node, in: state)
            ))
            return false
        }
        return !exhausted
    }

    private mutating func invokePromiseExecutor(
        _ executor: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        flushThrows()
        let prefix = Context(active: context.active, mode: .synchronousPrefix)
        let resolver = PatternValue(callback: .init(truth: .truthy), hint: .init(), presence: .defined)
        let outcomes = run(
            executor,
            parameters: [:],
            from: state,
            context: prefix,
            generatorArguments: Self.isGenerator(executor) ? [resolver, resolver] : nil
        )
        return resume(outcomes.map(executorResult), state: &state)
    }

    private mutating func possibleStates(
        for closures: [SyntaxNode],
        direct: Set<StableID>,
        awaited: Bool,
        from state: State,
        context: Context,
        generatorArguments: [PatternValue]? = nil,
        at node: SyntaxNode? = nil
    ) -> [State] {
        var possible = state
        possible.uninterrupted = false
        var paths = [possible]
        for closure in closures {
            let completes = awaited && direct.contains(closure.id)
            var replay = Context(active: context.active, mode: completes ? .completion : .synchronousPrefix)
            replay.deferredScope = direct.contains(closure.id) ? context.deferredScope
                : closure.firstChild(fieldName: "body")?.range.utf16Range
            if flow.hasAsyncIterators, let node {
                replay.callSites = context.callSites + [node.id]
            }
            let actuals = direct.contains(closure.id) && Self.isGenerator(closure) ? generatorArguments : nil
            var outcomes = run(closure, parameters: [:], from: possible, context: replay, generatorArguments: actuals)
            if direct.contains(closure.id), let node {
                recordIterators(createdBy: closure, at: node, context: context, in: &outcomes)
                publishReturnedIterators(at: node, in: &outcomes)
            } else {
                publishReturnedIterators(at: nil, in: &outcomes)
            }
            paths += outcomes.map(\.state)
        }
        return paths
    }

    mutating func sourceArgumentSnapshots(for node: SyntaxNode) -> [PatternValue] {
        // The primary walk has already recorded each binding at its source position. Reading
        // those bindings keeps a later operand from changing a previously constructed value.
        let source = flow
        return ScriptReceiverFlow.leadingArguments(in: node).map {
            PatternValue(callback: $0, hint: .init(), presence: .defined)
        } + ScriptReceiverFlow.invocationArguments(in: node).map { operand in
            argumentSnapshot(of: operand) { source.callbackValue(of: $0) }
        }
    }

    mutating func argumentSnapshot(
        of operand: SyntaxNode,
        observing value: (SyntaxNode) -> ScriptCallbackValue
    ) -> PatternValue {
        var state = State(values: [:])
        let context = Context(active: [], mode: .completion)
        return evaluatePatternValue(operand, state: &state, context: context, evaluating: false, observed: value)
            ?? .unknown
    }
}

extension ScriptInvocationEffects {
    func returnedIterator(_ value: SyntaxNode?, in state: State) -> ScriptIteratorFact? {
        guard flow.hasAsyncIterators,
              case let .references(references, definite)? = flow.callbackValue(of: value, overriding: {
                  capture($0, in: state)
              }).iterator
        else { return nil }
        return .references(references, definite: definite)
    }

    /// A function that returns an iterator makes its call's result that iterator.
    mutating func publishReturnedIterators(at node: SyntaxNode?, in outcomes: inout [Path]) {
        guard flow.hasAsyncIterators else { return }
        for index in outcomes.indices {
            guard let node, let iterator = outcomes[index].returnedIterator
            else { continue }
            switch outcomes[index].exit {
            case .returned, .returnedPromise:
                recordIterator(
                    iterator, at: flow.iteratorResultLocation(node.id), site: node.id, state: &outcomes[index].state
                )
            default:
                continue
            }
        }
    }
}
