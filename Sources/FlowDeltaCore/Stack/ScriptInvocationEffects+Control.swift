extension ScriptInvocationEffects {
    mutating func visitTry(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        let finalizer = node.firstChild(fieldName: "finalizer")
        var protected = context
        protected.hasFinalizer = context.hasFinalizer || finalizer != nil

        let checkpoint = stopCheckpoint()
        let fallsThrough = visit(body, state: &state, context: protected)
        var paths = takeStops(from: checkpoint)
        if fallsThrough {
            paths.append(Path(exit: .normal, state: state))
        }
        var allWrites = state.writes
        if let handler = node.firstChild(fieldName: "handler") {
            let thrown = paths.filter { $0.exit == .thrown }.map(\.state)
            paths.removeAll { $0.exit == .thrown }
            if !thrown.isEmpty {
                var caught = joined(thrown)
                if observedTry == node.id {
                    tryHandlerEntry = caught
                }
                if visit(handler, state: &caught, context: protected) {
                    paths.append(Path(exit: .normal, state: caught))
                }
                paths += takeStops(from: checkpoint)
                allWrites.formUnion(caught.writes)
            }
        }
        if let finalizer {
            if observedTry == node.id {
                let inputs = paths.filter {
                    if case .suspended = $0.exit {
                        return false
                    }
                    return $0.exit != .blocked
                }
                tryFinalizerEntry = joined(inputs.map(\.state))
            }
            var finalized: [Path] = []
            for var path in merged(paths) {
                allWrites.formUnion(path.state.writes)
                switch path.exit {
                case .suspended, .blocked:
                    finalized.append(path)
                    continue
                default:
                    break
                }
                finalized += finalize(finalizer, path: &path, checkpoint: checkpoint, context: context)
                allWrites.formUnion(path.state.writes)
            }
            paths = finalized
        }
        return resume(paths, including: allWrites, state: &state)
    }

    struct IteratorTryUpdates {
        var handler: [Location: ScriptReceiverFlow.Value] = [:]
        var finalizer: [Location: ScriptReceiverFlow.Value] = [:]
        var following: [Location: ScriptReceiverFlow.Value] = [:]
    }

    func iteratorUpdates(in state: State) -> [Location: ScriptCallbackValue] {
        let locations = Set(state.writes.map(\.location).filter {
            ScriptReceiverFlow.isIteratorLocation($0) && !ScriptReceiverFlow.isIteratorResult($0)
        })
        return state.values.filter { locations.contains($0.key) }
    }

    mutating func iteratorTryUpdates(for node: SyntaxNode) -> IteratorTryUpdates {
        observedTry = node.id
        var state = State(values: [:])
        let context = Context(active: [], mode: .completion)
        let continues = visitTry(node, state: &state, context: context)
        guard !exhausted else { return IteratorTryUpdates() }
        return IteratorTryUpdates(
            handler: tryHandlerEntry.map(tryUpdates(in:)) ?? [:],
            finalizer: tryFinalizerEntry.map(tryUpdates(in:)) ?? [:],
            following: continues ? tryUpdates(in: state) : [:]
        )
    }

    private func tryUpdates(in state: State) -> [Location: ScriptReceiverFlow.Value] {
        let iterators = iteratorUpdates(in: state)
        guard !iterators.isEmpty else { return [:] }
        var updates = iterators.mapValues { ScriptReceiverFlow.Value(hint: .init(), callback: $0) }
        for (location, hint) in state.receiverHints where location.scope.contains(offset) {
            updates[location] = ScriptReceiverFlow.Value(hint: hint, callback: capture(location, in: state) ?? .init())
        }
        return updates
    }

    private mutating func finalize(
        _ node: SyntaxNode, path: inout Path, checkpoint: Int, context: Context
    ) -> [Path] {
        guard case let .returnedPromise(settlement) = path.exit else {
            let fallsThrough = visit(node, state: &path.state, context: context)
            return takeStops(from: checkpoint) + (fallsThrough ? [path] : [])
        }

        if case let .finalizing(original, .resuming(frame)) = settlement {
            path = Path(
                exit: .returnedPromise(.finalizing(original, .resuming(frame.appending(node)))),
                state: path.state,
                returnedIterator: path.returnedIterator
            )
            return [path]
        }
        var prefix = context
        if context.mode != .synchronousPrefix, Self.isPending(settlement) {
            prefix.mode = .deferredPrefix
        }
        let fallsThrough = visit(node, state: &path.state, context: prefix)
        let body = node.children.first { $0.kind == "statement_block" } ?? node
        var finalized = fallsThrough ? [path] : []
        for replacement in takeStops(from: checkpoint) {
            let finalizer: Finalizer
            switch replacement.exit {
            case let .suspended(site) where context.mode != .synchronousPrefix:
                if let exits = resumeFinalizerTransfers(
                    body,
                    site: site,
                    pending: settlement,
                    originalExit: path.exit,
                    iterator: path.returnedIterator,
                    state: replacement.state,
                    context: context
                ) {
                    finalized += exits
                    continue
                }
                finalizer = .resuming(FinalizerFrame(body: body, site: site, active: context.active))
            case let .returnedPromise(pending) where Self.isPending(settlement):
                finalizer = .returning(pending, adopting: context.isAsync)
            case .returned where context.isAsync && Self.isPending(settlement):
                finalizer = .returningValue
            case .returned where Self.isPending(settlement), .thrown where Self.isPending(settlement),
                 .jump where Self.isPending(settlement):
                // A synchronous abrupt completion can leave a detached async task behind.
                var result = replacement
                widenContinuations([settlement], state: &result.state)
                finalized.append(result)
                continue
            default:
                finalized.append(replacement)
                continue
            }
            finalized.append(Path(
                exit: .returnedPromise(.finalizing(settlement, finalizer)),
                state: replacement.state,
                returnedIterator: Self.iteratorAfterFinalizer(replacement, original: path)
            ))
        }
        return finalized
    }

    private static func iteratorAfterFinalizer(_ replacement: Path, original: Path) -> ScriptIteratorFact? {
        switch replacement.exit {
        case .suspended: original.returnedIterator
        case .returned, .returnedPromise: replacement.returnedIterator
        default: nil
        }
    }

    private mutating func resumeFinalizerTransfers(
        _ body: SyntaxNode,
        site: Suspension,
        pending: Settlement,
        originalExit: Exit,
        iterator: ScriptIteratorFact?,
        state: State,
        context: Context
    ) -> [Path]? {
        guard !controls.isEmpty else { return nil }
        let roots = Self.possibleSuffix(of: body, after: site.offset)
        let transfers = possibleEnclosingTransfers(in: roots, after: site.offset)
        guard !transfers.isEmpty else { return nil }
        var resumed = state
        if let suffix = Self.statements(after: site.offset, in: body) {
            widenContinuations([pending], state: &resumed)
            return resumeAfterAwait(site, statements: suffix, from: resumed, context: context).map { path in
                path.exit == .normal ? Path(exit: originalExit, state: path.state, returnedIterator: iterator) : path
            }
        }
        // This suspension has no replayable suffix. Keep each possible enclosing jump alongside
        // the continuing promise and exceptional paths, with the affected bindings widened.
        widenContinuations([pending], including: roots, state: &resumed)
        let checkpoint = stopCheckpoint()
        for transfer in transfers {
            _ = visitJump(transfer, state: resumed)
        }
        return takeStops(from: checkpoint) + [
            Path(exit: originalExit, state: resumed, returnedIterator: iterator), Path(exit: .thrown, state: resumed)
        ]
    }

    private func possibleEnclosingTransfers(in roots: [SyntaxNode], after offset: Int) -> [SyntaxNode] {
        var pending = roots.map { (node: $0, hasLoop: false, hasSwitch: false) }
        var result: [SyntaxNode] = []
        while let (node, hasLoop, hasSwitch) = pending.popLast() {
            guard !ScriptReceiverFlow.callables.contains(node.kind) else { continue }
            let breaking = node.kind == "break_statement"
            if breaking || node.kind == "continue_statement", node.range.start.utf16Offset >= offset {
                if let label = node.firstChild(fieldName: "label")?.text {
                    if controls.contains(where: { $0.labels.contains(label) && (breaking || $0.isLoop) }) {
                        result.append(node)
                    }
                } else if !hasLoop, !breaking || !hasSwitch {
                    result.append(node)
                }
            }
            let loop = hasLoop || ScriptLoopCallbacks.loops.contains(node.kind)
            let switchBody = hasSwitch || node.kind == "switch_statement"
            pending += node.children.filter(Self.isOperand).map { ($0, loop, switchBody) }
        }
        return result
    }

    mutating func resume(_ paths: [Path], including writes: Set<Mutation> = [], state: inout State) -> Bool {
        flushThrows()
        let continuing = paths.filter { $0.exit == .normal }.map(\.state)
        if !continuing.isEmpty {
            state = joined(continuing)
        }
        state.writes.formUnion(writes)
        for path in paths where path.exit != .normal {
            if !continuing.isEmpty {
                state.uninterrupted = false
            }
            state.writes.formUnion(path.state.writes)
            stop(path)
        }
        return !continuing.isEmpty
    }

    mutating func visitBranches(
        _ branches: [SyntaxNode], of node: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        if node.kind == "binary_expression", let left = node.firstChild(fieldName: "left"),
           let right = branches.first,
           context.returning.contains(node.id) || context.awaiting.contains(node.id)
           || context.capturing.contains(node.id)
        {
            return visitLogicalValue(node, left: left, right: right, state: &state, context: context)
        }
        let branchIDs = Set(branches.map(\.id))
        for child in node.children where Self.isOperand(child) && !branchIDs.contains(child.id) {
            if !visit(child, state: &state, context: context) {
                return false
            }
        }
        if let evaluate = shortCircuitRight(of: node, state: state), let right = branches.first {
            return !evaluate || visit(right, state: &state, context: context)
        }
        let isSwitch = node.kind == "switch_statement"
        let checkpoint = stopCheckpoint()
        if isSwitch {
            controls.append(Control(id: node.id, isSwitch: true))
        }
        var outputs: [State] = []
        var continuing: [State] = []
        var interrupted = false
        for branch in branches {
            var output = state
            if visit(branch, state: &output, context: context) {
                if node.kind == "ternary_expression", context.capturing.contains(node.id) {
                    let results = operandResults(of: branch, in: &output)
                    output.results[node.id] = results
                }
                continuing.append(output)
            } else {
                interrupted = true
            }
            flushThrows()
            outputs.append(output)
        }
        if isSwitch {
            controls.removeLast()
            continuing += takeStops(from: checkpoint) { $0 == .jump(node.id, breaking: true) }.map(\.state)
        }
        if branches.count == 1 || node.kind != "if_statement" && node.kind != "ternary_expression" {
            continuing.append(state)
        }
        let outcomes = joined(outputs + continuing)
        state = continuing.isEmpty ? outcomes : joined(continuing)
        state.writes.formUnion(outcomes.writes)
        state.definite.formIntersection(outcomes.definite)
        if interrupted {
            state.uninterrupted = false
        }
        return !continuing.isEmpty
    }

    private mutating func visitLogicalValue(
        _ node: SyntaxNode, left: SyntaxNode, right: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        let leftNodes = Set(ScriptReceiverFlow.resultNodes(in: left).map(\.id))
        var collecting = context
        collecting.capturing.formUnion(leftNodes)
        collecting.returning.subtract(leftNodes)
        collecting.awaiting.subtract(leftNodes)
        guard visit(left, state: &state, context: collecting) else { return false }

        let results = operandResults(of: left, in: &state)
        let operation = node.firstChild(fieldName: "operator")?.text
        let paths = results.map { result in
            (result, Self.takesRight(operation, when: result.truth))
        }
        var continuation: [State] = []
        var writes: Set<Mutation> = []
        let stopping = paths.filter { $0.1 != true }.map(\.0)
        if !stopping.isEmpty {
            var short = state
            if publishLogical(
                stopping, at: node, iterator: returnedIterator(left, in: short), state: &short, context: context
            ) {
                continuation.append(short)
            }
            writes.formUnion(short.writes)
        }

        let evaluating = paths.filter { $0.1 != false }
        if !evaluating.isEmpty {
            var next = state
            let pending = evaluating.compactMap { result, _ -> Settlement? in
                if case let .promise(promise) = result {
                    return promise
                }
                return nil
            }
            if !pending.isEmpty {
                var deferred = next
                let detached = widenContinuations(pending, state: &deferred)
                next.detached.formUnion(detached)
            }
            if visit(right, state: &next, context: context) {
                if context.capturing.contains(node.id) {
                    let rightResults = operandResults(of: right, in: &next)
                    next.results[node.id] = rightResults
                } else if context.awaiting.contains(node.id) {
                    recordUnhandledAwaitRejection(of: right, state: &next)
                }
                if !stopping.isEmpty {
                    next.uninterrupted = false
                }
                continuation.append(next)
            }
            writes.formUnion(next.writes)
        }
        if !continuation.isEmpty {
            state = joined(continuation)
        }
        state.writes.formUnion(writes)
        return !continuation.isEmpty
    }

    func operandResults(of node: SyntaxNode, in state: inout State) -> [OperandResult] {
        if let result = ScriptReceiverFlow.resultOperand(in: node),
           let captured = state.results.removeValue(forKey: result.id)
        {
            return captured
        }
        let value = flow.callbackValue(of: node) { capture($0, in: state) }
        if let settlements = value.settlements {
            let other = value.untrackedTruth.map { truth -> OperandResult in
                switch truth {
                case .falsy, .nullish: .value(truth)
                case .truthy: .promise(.unknown)
                case .unknown: .unknown
                }
            }
            return settlements.map(OperandResult.promise) + other
        }
        return mayBeThenable(node, in: state) ? [.unknown] : [.value(value.truth)]
    }

    private mutating func publishLogical(
        _ results: [OperandResult],
        at node: SyntaxNode,
        iterator: ScriptIteratorFact?,
        state: inout State,
        context: Context
    ) -> Bool {
        if context.capturing.contains(node.id) {
            state.results[node.id] = results
            return true
        }
        let paths = results.flatMap { result -> [Path] in
            if context.returning.contains(node.id) {
                let exit: Exit = switch result {
                case let .value(truth): .returned(truth)
                case let .promise(settlement): .returnedPromise(settlement)
                case .unknown: .returnedPromise(.unknown)
                }
                return [Path(exit: exit, state: state, returnedIterator: iterator)]
            }
            switch result {
            case .value: return [Path(exit: .normal, state: state)]
            case let .promise(settlement): return settle(settlement, from: state)
            case .unknown: return settle(.unknown, from: state)
            }
        }
        return resume(paths, state: &state)
    }

    private func shortCircuitRight(of node: SyntaxNode, state: State) -> Bool? {
        guard let operation = node.firstChild(fieldName: "operator"), let left = node.firstChild(fieldName: "left")
        else { return nil }
        let truth = flow.callbackValue(of: left) { capture($0, in: state) }.truth
        return Self.takesRight(operation.text, when: truth)
    }

    static func takesRight(_ operation: String?, when truth: ScriptCallbackValue.Truth) -> Bool? {
        guard truth != .unknown else { return nil }
        return switch operation {
        case "&&": truth == .truthy
        case "||": truth != .truthy
        case "??": truth == .nullish
        default: nil
        }
    }

    /// Runs what a loop evaluates once before its first step. Returns the loop's result when no step runs.
    private mutating func enterLoop(_ node: SyntaxNode, state: inout State, context: Context) -> Bool? {
        let collection = node.firstChild(fieldName: "right")
        if let before = node.firstChild(fieldName: "initializer") ?? collection,
           !visit(before, state: &state, context: context)
        {
            return false
        }
        if node.kind == "for_in_statement", node.firstChild(fieldName: "operator")?.text == "of", let collection {
            let value = flow.callbackValue(of: collection) { capture($0, in: state) }
            escapeIteratorArguments([value], at: node.id, state: &state)
        }
        if ScriptReceiverFlow.isForAwait(node), !awaitIteratorStep(of: node, state: &state, context: context) {
            return false
        }
        let visitsHoles = node.firstChild(fieldName: "operator")?.text == "of"
        if collection?.kind == "array",
           collection?.children.allSatisfy({ !Self.isOperand($0) && (!visitsHoles || $0.kind != ",") }) == true
        {
            return true
        }
        return nil
    }

    mutating func visitLoop(
        _ node: SyntaxNode, labels: Set<String> = [], state: inout State, context: Context
    ) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        if let entered = enterLoop(node, state: &state, context: context) {
            return entered
        }
        let collection = node.firstChild(fieldName: "right")
        let visitsHoles = node.firstChild(fieldName: "operator")?.text == "of"
        let stepsAwait = ScriptReceiverFlow.isForAwait(node)
        let knownNonemptyArray = visitsHoles && collection?.kind == "array"
            && collection?.children.contains(where: Self.isOperand) == true
            && collection?.children.contains(where: { $0.kind == "spread_element" }) == false
        let condition = node.firstChild(fieldName: "condition").flatMap { $0.kind == "empty_statement" ? nil : $0 }
        let increment = node.firstChild(fieldName: "increment")
        let target = node.kind == "for_in_statement" ? node.firstChild(fieldName: "left") : nil
        let isRepeat = node.kind == "do_statement"
        let start = min(
            body.range.start.utf16Offset,
            condition?.range.start.utf16Offset ?? Int.max,
            target?.range.start.utf16Offset ?? Int.max
        )
        flushThrows()
        var entry = state
        var recurrent: State?
        var exit: State?
        while true {
            var iteration = entry
            if stepsAwait, recurrent != nil {
                _ = awaitIteratorStep(of: node, state: &iteration, context: context)
            }
            if !isRepeat {
                if let condition, !visit(condition, state: &iteration, context: context) {
                    flushThrows()
                    state = exit ?? iteration
                    state.writes.formUnion(iteration.writes)
                    state.uninterrupted = false
                    return exit != nil && !exhausted
                }
                flushThrows()
                let truth = knownNonemptyArray && recurrent == nil ? .truthy
                    : loopTruth(condition, collection: collection, state: iteration)
                if truth != .truthy {
                    exit = joined([exit, iteration].compactMap(\.self))
                }
                if truth == .falsy || truth == .nullish {
                    state = exit ?? iteration
                    return true
                }
            }
            let paths = visitIteration(
                node,
                target: target,
                body: body,
                labels: labels,
                state: &iteration,
                context: context
            )
            var returns = paths.breaks
            var backEdges = visitBackEdges(
                paths.backEdges,
                increment: increment,
                condition: isRepeat ? condition : nil,
                context: context,
                exits: &returns
            )
            if !returns.isEmpty {
                exit = joined([exit, joined(returns)].compactMap(\.self))
            }
            if backEdges.isEmpty || exhausted {
                state = exit ?? iteration
                return exit != nil && !exhausted
            }
            for index in backEdges.indices {
                backEdges[index].values = backEdges[index].values.filter { $0.key.scope.contains(start) }
                backEdges[index].receiverHints = backEdges[index].receiverHints.filter { $0.key.scope.contains(start) }
                backEdges[index].initialized = backEdges[index].initialized.filter { $0.scope.contains(start) }
                backEdges[index].maybeInitialized = backEdges[index].maybeInitialized
                    .filter { $0.scope.contains(start) }
            }
            // Back edges have all run the body. The first entry can reach the exit only through
            // the first condition check; blending it into later checks loses guaranteed first-iteration effects.
            let next = joined((recurrent.map { [$0] } ?? []) + backEdges)
            if next.values == entry.values, next.receiverHints == entry.receiverHints,
               next.initialized == entry.initialized,
               next.maybeInitialized == entry.maybeInitialized
            {
                return finishLoop(at: next, exit: exit ?? (knownNonemptyArray ? next : nil), state: &state)
            }
            recurrent = next
            entry = next
        }
    }

    private mutating func finishLoop(at fixed: State, exit: State?, state: inout State) -> Bool {
        state = exit ?? fixed
        state.writes.formUnion(fixed.writes)
        state.definite.formIntersection(fixed.definite)
        if exit == nil {
            stop(Path(exit: .blocked, state: state))
        }
        return exit != nil
    }

    private mutating func visitIteration(
        _ node: SyntaxNode,
        target: SyntaxNode?,
        body: SyntaxNode,
        labels: Set<String>,
        state: inout State,
        context: Context
    ) -> (breaks: [State], backEdges: [State]) {
        if let target {
            let bound: Bool = if ["array_pattern", "object_pattern"].contains(target.kind) {
                visitIterationPattern(target, in: node, state: &state, context: context)
            } else {
                visitPatternExpressions(target, state: &state, context: context)
                    && record(node, into: &state, context: context)
            }
            if !bound {
                return ([], [])
            }
        }
        let checkpoint = stopCheckpoint()
        controls.append(Control(id: node.id, isLoop: true, labels: labels))
        let fallsThrough = visit(body, state: &state, context: context)
        controls.removeLast()
        let breaks = takeStops(from: checkpoint) { $0 == .jump(node.id, breaking: true) }.map(\.state)
        let continues = takeStops(from: checkpoint) { $0 == .jump(node.id, breaking: false) }.map(\.state)
        return (breaks, continues + (fallsThrough ? [state] : []))
    }

    private mutating func visitBackEdges(
        _ paths: [State], increment: SyntaxNode?, condition: SyntaxNode?, context: Context, exits: inout [State]
    ) -> [State] {
        var result: [State] = []
        for var path in paths {
            defer { flushThrows() }
            if let increment, !visit(increment, state: &path, context: context) {
                continue
            }
            if let condition {
                if !visit(condition, state: &path, context: context) {
                    continue
                }
                let truth = loopTruth(condition, collection: nil, state: path)
                if truth != .truthy {
                    exits.append(path)
                }
                if truth == .falsy || truth == .nullish {
                    continue
                }
            }
            result.append(path)
        }
        return result
    }

    private func loopTruth(
        _ condition: SyntaxNode?, collection: SyntaxNode?, state: State
    ) -> ScriptCallbackValue.Truth {
        guard let condition else { return collection == nil ? .truthy : .unknown }
        return flow.callbackValue(of: condition) { capture($0, in: state) }.truth
    }

    mutating func visitJump(_ node: SyntaxNode, state: State) -> Bool {
        let breaking = node.kind == "break_statement"
        let label = node.firstChild(fieldName: "label")?.text
        if let destination = Self.jumpDestination(in: controls, label: label, breaking: breaking) {
            stop(Path(exit: .jump(destination, breaking: breaking), state: state))
        }
        return false
    }

    static func jumpDestination(in controls: [Control], label: String?, breaking: Bool) -> StableID? {
        controls.last { control in
            if let label {
                return control.labels.contains(label) && (breaking || control.isLoop)
            }
            return control.isLoop || breaking && control.isSwitch
        }?.id
    }

    mutating func visitLabel(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let (body, labels, _) = ScriptLoopCallbacks.labeledBody(of: node)
        guard body.id != node.id else { return true }
        if ScriptLoopCallbacks.loops.contains(body.kind) {
            return visitLoop(body, labels: labels, state: &state, context: context)
        }
        let checkpoint = stopCheckpoint()
        controls.append(Control(id: node.id, labels: labels))
        let fallsThrough = visit(body, state: &state, context: context)
        controls.removeLast()
        let breaks = takeStops(from: checkpoint) { $0 == .jump(node.id, breaking: true) }.map(\.state)
        let paths = breaks + (fallsThrough ? [state] : [])
        guard !paths.isEmpty else { return false }
        state = joined(paths)
        return true
    }
}
