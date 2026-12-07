/// Replays callback effects from the values present when the invocation runs.
struct ScriptInvocationEffects {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    private enum Mode: Hashable {
        case synchronousPrefix
        case completion
    }

    private struct State {
        var values: [Location: ScriptCallbackValue]
        var initialized: Set<Location> = []
        var writes: Set<Mutation> = []
        var definite: Set<StableID> = []
        var uninterrupted = true
    }

    private struct Key: Hashable {
        let callable: StableID
        let mode: Mode
        let active: Set<StableID>
        let values: [Location: ScriptCallbackValue]
        let initialized: Set<Location>
    }

    private struct Context {
        let active: Set<StableID>
        let mode: Mode
    }

    private struct Control {
        var isLoop = false
        var isSwitch = false
        var labels: Set<String> = []
        var breaks: [State] = []
        var continues: [State] = []
    }

    let flow: ScriptReceiverFlow
    let offset: Int
    let captureOffset: Int
    private var visitsLeft: Int
    private var exhausted = false
    private var transfers: [Key: State] = [:]
    private var stops: [State] = []
    private var controls: [Control] = []

    init(flow: ScriptReceiverFlow, node: SyntaxNode, visitLimit: Int = 50000) {
        self.flow = flow
        offset = node.range.start.utf16Offset
        captureOffset = node.range.end.utf16Offset
        visitsLeft = visitLimit
    }

    mutating func effects(
        of node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue,
        overriding: [Location: ScriptCallbackValue]
    ) -> (writes: [Mutation], definite: Set<StableID>) {
        let initial = State(values: overriding)
        var result = initial
        let awaited = flow.awaitedCalls.contains(node.id)
        let executor = flow.promiseExecutor(in: node, closures: closures)
        invoke(
            node,
            closures: closures,
            direct: direct,
            state: &result,
            context: Context(active: [], mode: awaited ? .completion : .synchronousPrefix)
        )
        if exhausted {
            result = initial
            widen(
                closures.filter { !$0.kind.contains("generator") }.compactMap { $0.firstChild(fieldName: "body") },
                state: &result
            )
        }
        let published = result.writes.filter { $0.location.scope.contains(offset) }
        return (Array(published), exhausted || (executor == nil && !awaited) ? [] : result.definite)
    }

    private func capture(_ location: Location, in state: State) -> ScriptCallbackValue? {
        if let current = state.values[location] {
            return current
        }
        guard location.scope.contains(offset) else { return nil }
        let position = location.scope.contains(captureOffset) ? captureOffset : offset
        return flow.binding(location.name, at: position, in: location.scope)?.scriptCallback
    }

    private mutating func run(_ closure: SyntaxNode, from state: State, context: Context) -> State {
        guard !exhausted, !closure.kind.contains("generator"),
              let body = closure.firstChild(fieldName: "body") else { return state }
        let range = body.range.utf16Range
        let incoming = state.values.filter { !range.contains($0.key.scope.lowerBound) }
        let initialized = state.initialized.filter { !range.contains($0.scope.lowerBound) }
        let key = Key(
            callable: closure.id,
            mode: context.mode,
            active: context.active,
            values: incoming,
            initialized: initialized
        )
        if let cached = transfers[key] {
            return applying(cached, to: state)
        }

        // Transfer local state and effects independently of writes that the caller already made.
        var result = State(values: incoming, initialized: initialized)
        if context.active.contains(closure.id) || context.active.count >= 16 {
            widen([body], state: &result)
        } else {
            let callerControls = controls
            let callerStops = stops
            controls = []
            stops = []
            let nested = Context(active: context.active.union([closure.id]), mode: context.mode)
            let fallsThrough = visit(body, state: &result, context: nested)
            if !stops.isEmpty {
                let completed = joined(stops + (fallsThrough ? [result] : []))
                result.writes.formUnion(completed.writes)
                result.values = completed.values
                result.initialized = completed.initialized
                result.definite.formIntersection(completed.definite)
                result.uninterrupted = result.uninterrupted && completed.uninterrupted
            }
            stops = callerStops
            controls = callerControls
        }

        result.values = result.values.filter { location, value in
            !range.contains(location.scope.lowerBound) && incoming[location] != value
        }
        result.initialized = result.initialized.filter { !range.contains($0.scope.lowerBound) }
        if !exhausted {
            transfers[key] = result
        }
        return applying(result, to: state)
    }

    private func applying(_ transfer: State, to initial: State) -> State {
        var result = initial
        result.values.merge(transfer.values, uniquingKeysWith: { _, new in new })
        result.initialized.formUnion(transfer.initialized)
        result.writes.formUnion(transfer.writes)
        if result.uninterrupted {
            result.definite.formUnion(transfer.definite)
        }
        result.uninterrupted = result.uninterrupted && transfer.uninterrupted
        return result
    }

    @discardableResult
    private mutating func visit(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard visitsLeft > 0 else {
            exhausted = true
            return false
        }
        visitsLeft -= 1
        if ScriptReceiverFlow.callables.contains(node.kind) || node.kind.hasSuffix("comment") {
            return true
        }
        if ScriptReceiverFlow.logicalOperator(node) != nil, let left = node.firstChild(fieldName: "left"),
           let right = node.firstChild(fieldName: "right")
        {
            return visitLogicalAssignment(node, left: left, right: right, state: &state, context: context)
        }
        if ScriptLoopCallbacks.loops.contains(node.kind) {
            return visitLoop(node, state: &state, context: context)
        }
        switch node.kind {
        case "labeled_statement":
            return visitLabel(node, state: &state, context: context)
        case "break_statement", "continue_statement":
            return visitJump(node, state: state)
        default:
            break
        }
        let branches = ScriptReceiverFlow.branches(of: node)
        if !branches.isEmpty {
            return visitBranches(branches, of: node, state: &state, context: context)
        }
        if ScriptReceiverFlow.isInvocation(node) {
            return visitInvocation(node, state: &state, context: context)
        }
        for child in node.children where child.isNamed {
            if !visit(child, state: &state, context: context) {
                return false
            }
        }
        record(node, into: &state)
        return finish(node, state: &state, mode: context.mode)
    }

    private mutating func finish(_ node: SyntaxNode, state: inout State, mode: Mode) -> Bool {
        switch node.kind {
        case "throw_statement":
            state.uninterrupted = false
            stops.append(state)
            return false
        case "return_statement":
            stops.append(state)
            return false
        case "await_expression" where mode == .synchronousPrefix:
            stops.append(state)
            return false
        case "member_expression", "subscript_expression":
            state.uninterrupted = false
        default:
            break
        }
        return true
    }

    private mutating func visitLogicalAssignment(
        _ node: SyntaxNode, left: SyntaxNode, right: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        guard visit(left, state: &state, context: context) else { return false }
        let taken = flow.logicalAssignmentTaken(node) { capture($0, in: state) }
        if taken == false {
            return true
        }
        if taken == true {
            guard visit(right, state: &state, context: context) else { return false }
            record(node, into: &state)
            return true
        }
        var assigned = state
        if visit(right, state: &assigned, context: context) {
            record(node, into: &assigned)
            state = joined([state, assigned])
        } else {
            state.uninterrupted = false
            state.writes.formUnion(assigned.writes)
        }
        return true
    }

    private mutating func visitBranches(
        _ branches: [SyntaxNode], of node: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        let branchIDs = Set(branches.map(\.id))
        let finalizer = node.firstChild(fieldName: "finalizer")
        for child in node.children where child.isNamed && !branchIDs.contains(child.id) && child.id != finalizer?.id {
            if !visit(child, state: &state, context: context) {
                return false
            }
        }
        if let evaluate = shortCircuitRight(of: node, state: state), let right = branches.first {
            return !evaluate || visit(right, state: &state, context: context)
        }
        let isSwitch = node.kind == "switch_statement"
        if isSwitch {
            controls.append(Control(isSwitch: true))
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
            continuing += controls.removeLast().breaks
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
        if let finalizer, !visit(finalizer, state: &state, context: context) {
            return false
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

    private mutating func visitInvocation(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let callee = node.firstChild(fieldName: "function")?.id
        var direct = ScriptCallbackValue()
        var targets: Set<StableID> = []
        for operand in ScriptReceiverFlow.invocationOperands(in: node) {
            guard visit(operand, state: &state, context: context) else { return false }
            let value = flow.callbackValue(of: operand) { capture($0, in: state) }
            if operand.id == callee {
                direct = value
            }
            if operand.fieldName != "constructor" {
                targets.formUnion(value.targets)
            }
        }
        let closures = targets.sorted().compactMap { flow.callableNodes[$0] }
        invoke(node, closures: closures, direct: direct, state: &state, context: context)
        return !exhausted
    }

    private mutating func invoke(
        _ node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue,
        state: inout State,
        context: Context
    ) {
        if let executor = flow.promiseExecutor(in: node, closures: closures) {
            state = run(executor, from: state, context: Context(active: context.active, mode: .synchronousPrefix))
            return
        }
        let known = direct.targets.count == 1 && direct.truth == .truthy
            ? closures.first(where: { direct.targets.contains($0.id) }) : nil
        let awaited = context.mode == .completion && flow.awaitedCalls.contains(node.id)
        var possibleClosures = closures
        if let closure = known {
            let mode: Mode = awaited ? .completion : .synchronousPrefix
            state = run(closure, from: state, context: Context(active: context.active, mode: mode))
            possibleClosures.removeAll { $0.id == closure.id }
        }
        guard !flow.completesImmediately(node) else { return }
        if known == nil {
            state.uninterrupted = false
        }
        if !possibleClosures.isEmpty {
            var possible = state
            possible.uninterrupted = false
            var paths = [possible]
            for closure in possibleClosures {
                let completes = awaited && direct.targets.contains(closure.id)
                let replay = Context(active: context.active, mode: completes ? .completion : .synchronousPrefix)
                paths.append(run(closure, from: possible, context: replay))
            }
            state = joined(paths)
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
                || target.map { flow.isImmediatelyWritable($0, from: offset, initialized: state.initialized) } == true)
        for write in mutations {
            state.writes.insert(write)
            state.values[write.location] = write.callback
            if node.kind == "variable_declarator" {
                state.initialized.insert(write.location)
            }
            if state.uninterrupted, writesAtomically {
                state.definite.insert(write.site)
            }
        }
        state.uninterrupted = state.uninterrupted && writesAtomically
    }

    /// A monotone summary for recursion or an exhausted replay. Scan each reachable body once, then join
    /// values and discover new possible callees until the reachable set and bindings stabilize.
    private func widen(_ roots: [SyntaxNode], state: inout State) {
        state.uninterrupted = false
        var pending = roots
        var visited: Set<StableID> = []
        var assignments: [SyntaxNode] = []
        var invocations: [SyntaxNode] = []
        var followed: Set<StableID> = []
        while true {
            while let node = pending.popLast() {
                guard !ScriptReceiverFlow.callables.contains(node.kind), visited.insert(node.id).inserted else {
                    continue
                }
                pending.append(contentsOf: node.children.filter(\.isNamed))
                if ScriptReceiverFlow.writtenValue(of: node).0 != nil {
                    assignments.append(node)
                }
                if ScriptReceiverFlow.isInvocation(node) {
                    invocations.append(node)
                }
            }
            let before = state.values
            for node in assignments {
                for write in flow.writes(at: node, overriding: { capture($0, in: state) }) {
                    let old = capture(write.location, in: state) ?? ScriptCallbackValue()
                    state.values[write.location] = old.joined(with: write.callback)
                    state.writes.insert(write)
                }
            }
            for node in invocations {
                for operand in ScriptReceiverFlow.callbackOperands(in: node) {
                    let value = flow.callbackValue(of: operand) { capture($0, in: state) }
                    for id in value.targets.sorted() where followed.insert(id).inserted {
                        if let closure = flow.callableNodes[id], !closure.kind.contains("generator"),
                           let body = closure.firstChild(fieldName: "body")
                        {
                            pending.append(body)
                        }
                    }
                }
            }
            if pending.isEmpty, before == state.values {
                return
            }
        }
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
            result.initialized.formIntersection(path.initialized)
            result.writes.formUnion(path.writes)
            result.definite.formIntersection(path.definite)
            result.uninterrupted = result.uninterrupted && path.uninterrupted
        }
        return result
    }
}

extension ScriptInvocationEffects {
    private mutating func visitLoop(
        _ node: SyntaxNode, labels: Set<String> = [], state: inout State, context: Context
    ) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        let collection = node.firstChild(fieldName: "right")
        if let before = node.firstChild(fieldName: "initializer") ?? collection,
           !visit(before, state: &state, context: context)
        {
            return false
        }
        if collection?.kind == "array", collection?.children.allSatisfy({ !$0.isNamed }) == true {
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
        var exit: State?
        while true {
            var iteration = entry
            if !isRepeat {
                if let condition, !visit(condition, state: &iteration, context: context) {
                    return false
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
            let next = joined([entry] + backEdges)
            if next.values == entry.values, next.initialized == entry.initialized {
                state = exit ?? next
                state.writes.formUnion(next.writes)
                state.definite.formIntersection(next.definite)
                return exit != nil
            }
            entry = next
        }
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
        controls.append(Control(isLoop: true, labels: labels))
        let fallsThrough = visit(body, state: &state, context: context)
        let jumps = controls.removeLast()
        return (jumps.breaks, jumps.continues + (fallsThrough ? [state] : []))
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

    private mutating func visitJump(_ node: SyntaxNode, state: State) -> Bool {
        let breaking = node.kind == "break_statement"
        let label = node.firstChild(fieldName: "label")?.text
        if let index = controls.lastIndex(where: { control in
            if let label {
                return control.labels.contains(label) && (breaking || control.isLoop)
            }
            return control.isLoop || breaking && control.isSwitch
        }) {
            if breaking {
                controls[index].breaks.append(state)
            } else {
                controls[index].continues.append(state)
            }
        }
        return false
    }

    private mutating func visitLabel(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let (body, labels, _) = ScriptLoopCallbacks.labeledBody(of: node)
        guard body.id != node.id else { return true }
        if ScriptLoopCallbacks.loops.contains(body.kind) {
            return visitLoop(body, labels: labels, state: &state, context: context)
        }
        controls.append(Control(labels: labels))
        let fallsThrough = visit(body, state: &state, context: context)
        let paths = controls.removeLast().breaks + (fallsThrough ? [state] : [])
        guard !paths.isEmpty else { return false }
        state = joined(paths)
        return true
    }
}
