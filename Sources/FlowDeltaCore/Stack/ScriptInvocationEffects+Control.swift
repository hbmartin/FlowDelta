extension ScriptInvocationEffects {
    mutating func visitTry(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        let finalizer = node.firstChild(fieldName: "finalizer")
        var protected = context
        protected.hasFinalizer = context.hasFinalizer || finalizer != nil

        let checkpoint = stops.count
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
                if visit(handler, state: &caught, context: protected) {
                    paths.append(Path(exit: .normal, state: caught))
                }
                paths += takeStops(from: checkpoint)
                allWrites.formUnion(caught.writes)
            }
        }
        if let finalizer {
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

    private mutating func finalize(
        _ node: SyntaxNode, path: inout Path, checkpoint: Int, context: Context
    ) -> [Path] {
        guard case let .returnedPromise(settlement) = path.exit else {
            let fallsThrough = visit(node, state: &path.state, context: context)
            return takeStops(from: checkpoint) + (fallsThrough ? [path] : [])
        }

        var prefix = context
        let canInterleave = context.mode == .completion && Self.isPending(settlement)
        if canInterleave {
            prefix.mode = .deferredPrefix
        }
        let fallsThrough = visit(node, state: &path.state, context: prefix)
        var finalized = fallsThrough ? [path] : []
        for replacement in takeStops(from: checkpoint) {
            if case let .suspended(site) = replacement.exit, canInterleave {
                finalized += finishSuspendedFinalizer(
                    node, site: site, settlement: settlement, state: replacement.state, context: context
                )
            } else {
                finalized.append(replacingReturn(with: replacement, original: settlement))
            }
        }
        return finalized
    }

    private mutating func replacingReturn(with path: Path, original: Settlement) -> Path {
        switch path.exit {
        case .suspended, .blocked:
            return path
        default:
            // Replacing the return does not cancel work the adopted promise has already started.
            let deferred = settle(original, from: path.state).map(\.state)
            return Path(exit: path.exit, state: joined([path.state] + deferred))
        }
    }

    private mutating func finishSuspendedFinalizer(
        _ node: SyntaxNode, site: Suspension, settlement: Settlement, state: State, context: Context
    ) -> [Path] {
        let body = node.children.first { $0.kind == "statement_block" } ?? node
        let settled = settle(settlement, from: state)
        guard let statements = Self.statements(after: site.offset, in: body) else {
            // The original promise and the remainder of a complex finalizer can execute in either order.
            let suffix = Self.possibleSuffix(of: body, after: site.offset)
            var before = state
            widen(suffix, state: &before)
            var after = joined([state] + settled.map(\.state))
            widen(suffix, state: &after)
            return [
                Path(exit: .returnedPromise(settlement), state: before),
                Path(exit: .returned, state: after),
                Path(exit: .thrown, state: after)
            ]
                + settled.map { Path(exit: adoptedExit(after: $0), state: after) }
        }

        // At an await in the finalizer, already started work can also settle before execution resumes.
        var finalized: [Path] = []
        for resumed in resumeAfterAwait(site, statements: statements, from: state, context: context) {
            finalized.append(resumed.exit == .normal
                ? Path(exit: .returnedPromise(settlement), state: resumed.state)
                : replacingReturn(with: resumed, original: settlement))
        }
        for outcome in settled {
            let completion = adoptedExit(after: outcome)
            let resumed = resumeAfterAwait(site, statements: statements, from: outcome.state, context: context)
            finalized += resumed.map { $0.exit == .normal ? Path(exit: completion, state: $0.state) : $0 }
        }
        return merged(finalized)
    }

    private func adoptedExit(after outcome: Path) -> Exit {
        switch outcome.exit {
        case .thrown: .returnedPromise(.rejected)
        case .normal: .returnedPromise(.fulfilled)
        default: outcome.exit
        }
    }

    /// Keeps possible writes even on a path that cannot continue past this boundary.
    mutating func resume(_ paths: [Path], including writes: Set<Mutation> = [], state: inout State) -> Bool {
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
            stops.append(path)
        }
        return !continuing.isEmpty
    }

    mutating func visitBranches(
        _ branches: [SyntaxNode], of node: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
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
        let checkpoint = stops.count
        if isSwitch {
            controls.append(Control(id: node.id, isSwitch: true))
        }
        var outputs: [State] = []
        var continuing: [State] = []
        var interrupted = false
        for branch in branches {
            var output = state
            if visit(branch, state: &output, context: context) {
                continuing.append(output)
            } else {
                interrupted = true
            }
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

    private func shortCircuitRight(of node: SyntaxNode, state: State) -> Bool? {
        guard let operation = node.firstChild(fieldName: "operator"), let left = node.firstChild(fieldName: "left")
        else { return nil }
        let truth = flow.callbackValue(of: left) { capture($0, in: state) }.truth
        guard truth != .unknown else { return nil }
        return switch operation.text {
        case "&&": truth == .truthy
        case "||": truth != .truthy
        case "??": truth == .nullish
        default: nil
        }
    }

    mutating func visitLoop(
        _ node: SyntaxNode, labels: Set<String> = [], state: inout State, context: Context
    ) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        let collection = node.firstChild(fieldName: "right")
        if let before = node.firstChild(fieldName: "initializer") ?? collection,
           !visit(before, state: &state, context: context)
        {
            return false
        }
        let visitsHoles = node.firstChild(fieldName: "operator")?.text == "of"
        if collection?.kind == "array",
           collection?.children.allSatisfy({ !Self.isOperand($0) && (!visitsHoles || $0.kind != ",") }) == true
        {
            return true
        }
        let condition = node.firstChild(fieldName: "condition").flatMap { $0.kind == "empty_statement" ? nil : $0 }
        let increment = node.firstChild(fieldName: "increment")
        let target = node.kind == "for_in_statement" ? node.firstChild(fieldName: "left") : nil
        let isRepeat = node.kind == "do_statement"
        let start = min(
            body.range.start.utf16Offset,
            condition?.range.start.utf16Offset ?? Int.max,
            target?.range.start.utf16Offset ?? Int.max
        )
        var entry = state
        var recurrent: State?
        var exit: State?
        while true {
            var iteration = entry
            if !isRepeat {
                if let condition, !visit(condition, state: &iteration, context: context) {
                    state = exit ?? iteration
                    state.writes.formUnion(iteration.writes)
                    state.uninterrupted = false
                    return exit != nil && !exhausted
                }
                let truth = loopTruth(condition, collection: collection, state: iteration)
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
                backEdges[index].initialized = backEdges[index].initialized.filter { $0.scope.contains(start) }
            }
            // Back edges have all run the body. The first entry can reach the exit only through
            // the first condition check; blending it into later checks loses guaranteed first-iteration effects.
            let next = joined((recurrent.map { [$0] } ?? []) + backEdges)
            if next.values == entry.values, next.initialized == entry.initialized {
                return finishLoop(at: next, exit: exit, state: &state)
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
            stops.append(Path(exit: .blocked, state: state))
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
            guard visit(target, state: &state, context: context) else { return ([], []) }
            record(node, into: &state)
        }
        let checkpoint = stops.count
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
        if let destination = controls.last(where: { control in
            if let label {
                return control.labels.contains(label) && (breaking || control.isLoop)
            }
            return control.isLoop || breaking && control.isSwitch
        }) {
            stops.append(Path(exit: .jump(destination.id, breaking: breaking), state: state))
        }
        return false
    }

    mutating func visitLabel(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let (body, labels, _) = ScriptLoopCallbacks.labeledBody(of: node)
        guard body.id != node.id else { return true }
        if ScriptLoopCallbacks.loops.contains(body.kind) {
            return visitLoop(body, labels: labels, state: &state, context: context)
        }
        let checkpoint = stops.count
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
