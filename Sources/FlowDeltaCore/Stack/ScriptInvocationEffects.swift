/// Replays callback effects from a call site's values. The syntax identifies bindings, but the values of captures
/// come from the invocation and from earlier operations on that path.
struct ScriptInvocationEffects {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    private struct State {
        var values: [Location: ScriptCallbackValue]
        var writes: Set<Mutation> = []
        var definite: Set<StableID> = []
        /// A possible throw or an unmodeled path can prevent subsequent operations from running.
        var uninterrupted = true
    }

    let flow: ScriptReceiverFlow
    let offset: Int

    func effects(
        of node: SyntaxNode, closures: [SyntaxNode], overriding: [Location: ScriptCallbackValue]
    ) -> (writes: [Mutation], definite: Set<StableID>) {
        let initial = State(values: overriding)
        if let executor = flow.promiseExecutor(in: node, closures: closures) {
            let result = run(executor, from: initial, active: [])
            return (Array(result.writes.filter { $0.location.scope.contains(offset) }), result.definite)
        }
        let writes = closures.reduce(into: Set<Mutation>()) { writes, closure in
            writes.formUnion(run(closure, from: initial, active: []).writes)
        }
        return (Array(writes.filter { $0.location.scope.contains(offset) }), [])
    }

    private func capture(_ location: Location, in state: State) -> ScriptCallbackValue? {
        if let current = state.values[location] {
            return current
        }
        guard location.scope.contains(offset) else { return nil }
        return flow.binding(location.name, at: offset, in: location.scope)?.scriptCallback
    }

    private func run(_ closure: SyntaxNode, from state: State, active: Set<StableID>) -> State {
        guard !closure.kind.contains("generator"), let body = closure.firstChild(fieldName: "body") else {
            return state
        }
        var result = state
        if active.contains(closure.id) || active.count >= 16 {
            widen(body, state: &result)
        } else {
            _ = visit(body, state: &result, active: active.union([closure.id]))
        }
        // A later invocation of the same syntax starts with fresh local bindings.
        let range = body.range.utf16Range
        result.values = result.values.filter { location, _ in !range.contains(location.scope.lowerBound) }
        return result
    }

    @discardableResult
    private func visit(_ node: SyntaxNode, state: inout State, active: Set<StableID>) -> Bool {
        if ScriptReceiverFlow.callables.contains(node.kind) || node.kind.hasSuffix("comment") {
            return true
        }
        if ScriptReceiverFlow.logicalOperator(node) != nil, let left = node.firstChild(fieldName: "left"),
           let right = node.firstChild(fieldName: "right")
        {
            return visitLogicalAssignment(node, left: left, right: right, state: &state, active: active)
        }
        if ScriptLoopCallbacks.loops.contains(node.kind) {
            widen(node, state: &state, publishWrites: false)
            // Loop-carried writes can change a guard, but only executed operations publish effects.
            var iteration = state
            for child in node.children where child.isNamed {
                if !visit(child, state: &iteration, active: active) {
                    break
                }
            }
            state = joined([state, iteration])
            return true
        }
        let branches = ScriptReceiverFlow.branches(of: node)
        if !branches.isEmpty {
            return visitBranches(branches, of: node, state: &state, active: active)
        }
        for child in node.children where child.isNamed {
            if !visit(child, state: &state, active: active) {
                return false
            }
        }
        if ScriptReceiverFlow.isInvocation(node) {
            invoke(node, state: &state, active: active)
        }
        record(node, into: &state)
        return continues(after: node, state: &state)
    }

    private func continues(after node: SyntaxNode, state: inout State) -> Bool {
        switch node.kind {
        case "throw_statement":
            state.uninterrupted = false
            return false
        case "await_expression", "return_statement", "break_statement", "continue_statement":
            return false
        case "member_expression", "subscript_expression":
            state.uninterrupted = false
        default:
            break
        }
        return true
    }

    private func visitLogicalAssignment(
        _ node: SyntaxNode, left: SyntaxNode, right: SyntaxNode, state: inout State, active: Set<StableID>
    ) -> Bool {
        guard visit(left, state: &state, active: active) else { return false }
        let taken = flow.logicalAssignmentTaken(node) { capture($0, in: state) }
        if taken == false {
            return true
        }
        if taken == true {
            guard visit(right, state: &state, active: active) else { return false }
            record(node, into: &state)
            return true
        }
        var assigned = state
        if visit(right, state: &assigned, active: active) {
            record(node, into: &assigned)
        } else {
            assigned.uninterrupted = false
        }
        state = joined([state, assigned])
        return true
    }

    private func visitBranches(
        _ branches: [SyntaxNode], of node: SyntaxNode, state: inout State, active: Set<StableID>
    ) -> Bool {
        let branchIDs = Set(branches.map(\.id))
        let finalizer = node.firstChild(fieldName: "finalizer")
        for child in node.children where child.isNamed && !branchIDs.contains(child.id) && child.id != finalizer?.id {
            if !visit(child, state: &state, active: active) {
                return false
            }
        }
        if let operation = node.firstChild(fieldName: "operator"), let left = node.firstChild(fieldName: "left"),
           ["&&", "||", "??"].contains(operation.text), let right = branches.first
        {
            let truth = flow.callbackValue(of: left) { capture($0, in: state) }.truth
            if truth != .unknown {
                let evaluate = switch operation.text {
                case "&&": truth == .truthy
                case "||": truth != .truthy
                default: truth == .nullish
                }
                return !evaluate || visit(right, state: &state, active: active)
            }
        }
        var outputs = branches.map { branch -> (state: State, continues: Bool) in
            var output = state
            let continues = visit(branch, state: &output, active: active)
            return (output, continues)
        }
        if branches.count == 1 || node.kind != "if_statement" && node.kind != "ternary_expression" {
            outputs.append((state, true))
        }
        state = joined(outputs.map(\.state))
        if outputs.contains(where: { !$0.continues }) {
            state.uninterrupted = false
        }
        if let finalizer, !visit(finalizer, state: &state, active: active) {
            return false
        }
        return outputs.contains { $0.continues }
    }

    private func invoke(_ node: SyntaxNode, state: inout State, active: Set<StableID>) {
        let override = { [state] location in capture(location, in: state) }
        let targets = ScriptReceiverFlow.callbackOperands(in: node).reduce(into: Set<StableID>()) {
            $0.formUnion(flow.callbackValue(of: $1, overriding: override).targets)
        }
        let closures = targets.compactMap { flow.callableNodes[$0] }
        if let executor = flow.promiseExecutor(in: node, closures: closures) {
            state = run(executor, from: state, active: active)
            return
        }
        let callee = node.firstChild(fieldName: "function")
        let direct = flow.callbackValue(of: callee, overriding: override)
        if direct.targets.count == 1, targets == direct.targets, let closure = closures.first,
           direct.truth == .truthy
        {
            state = run(closure, from: state, active: active)
        } else if !flow.completesImmediately(node) {
            var possible = state
            possible.uninterrupted = false
            state = joined([possible] + closures.map { run($0, from: possible, active: active) })
        }
    }

    private func record(_ node: SyntaxNode, into state: inout State) {
        let mutations = flow.writes(at: node) { capture($0, in: state) }
        if mutations.isEmpty {
            return
        }
        let (target, _) = ScriptReceiverFlow.writtenValue(of: node)
        let writesAtomically = target?.kind == "identifier"
            && (node.kind == "variable_declarator"
                || target.map { flow.isImmediatelyWritable($0, from: offset) } == true)
        for write in mutations {
            state.writes.insert(write)
            state.values[write.location] = write.callback
            if state.uninterrupted, writesAtomically {
                state.definite.insert(write.site)
            }
        }
        state.uninterrupted = state.uninterrupted && writesAtomically
    }

    private func widen(_ root: SyntaxNode, state: inout State, publishWrites: Bool = true) {
        state.uninterrupted = false
        var widened = state
        var pending = [root]
        var followed: Set<StableID> = []
        while let node = pending.popLast() {
            guard !ScriptReceiverFlow.callables.contains(node.kind) else { continue }
            record(node, into: &widened)
            pending.append(contentsOf: node.children.filter(\.isNamed))
            if publishWrites, ScriptReceiverFlow.isInvocation(node) {
                let operands = ScriptReceiverFlow.callbackOperands(in: node)
                let targets = operands.reduce(into: Set<StableID>()) { result, operand in
                    result.formUnion(flow.callbackValue(of: operand) { capture($0, in: widened) }.targets)
                    result.formUnion(flow.callbackValue(of: operand) { capture($0, in: state) }.targets)
                }
                for target in targets where followed.insert(target).inserted {
                    if let closure = flow.callableNodes[target], !closure.kind.contains("generator"),
                       let body = closure.firstChild(fieldName: "body")
                    {
                        pending.append(body)
                    }
                }
            }
        }
        if !publishWrites {
            widened.writes = state.writes
        }
        state = joined([state, widened])
    }

    private func joined(_ paths: [State]) -> State {
        guard var result = paths.first else { return State(values: [:]) }
        for path in paths.dropFirst() {
            let locations = Set(result.values.keys).union(path.values.keys)
            var values: [Location: ScriptCallbackValue] = [:]
            for location in locations {
                let left = capture(location, in: result) ?? ScriptCallbackValue()
                let right = capture(location, in: path) ?? ScriptCallbackValue()
                values[location] = left.joined(with: right)
            }
            result.values = values
            result.writes.formUnion(path.writes)
            result.definite.formIntersection(path.definite)
            result.uninterrupted = result.uninterrupted && path.uninterrupted
        }
        return result
    }
}
