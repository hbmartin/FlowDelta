/// Computes the callable targets that can reach calls on any loop iteration.
struct ScriptLoopCallbacks {
    typealias Location = ScriptReceiverFlow.Location
    typealias State = [Location: ScriptCallbackValue]

    struct Control {
        let isLoop: Bool
        var isSwitch = false
        var labels: Set<String> = []
        var breaks: [State] = []
        var continues: [State] = []
    }

    let flow: ScriptReceiverFlow
    var calls: [StableID: Set<StableID>] = [:]
    var reached: Set<StableID> = []
    var invocationMutations: Set<ScriptReceiverFlow.Mutation> = []
    var controls: [Control] = []
    private var observedLeaves: Set<StableID> = []
    private var observedValues: [StableID: ScriptCallbackValue] = [:]

    init(flow: ScriptReceiverFlow) {
        self.flow = flow
    }

    mutating func replayLoop(
        _ node: SyntaxNode, incoming: State, labels: Set<String> = []
    ) -> (entry: State, exit: State) {
        guard let body = node.firstChild(fieldName: "body") else { return (incoming, incoming) }
        let kind = node.kind
        let condition = node.firstChild(fieldName: "condition")
        let increment = node.firstChild(fieldName: "increment")
        let start = min(body.range.start.utf16Offset, condition?.range.start.utf16Offset ?? Int.max)
        var entry = incoming
        while true {
            var state = entry
            if kind != "do_statement", let condition {
                replay(condition, state: &state)
            }
            if kind == "for_in_statement", let target = node.firstChild(fieldName: "left") {
                replay(target, state: &state)
                assign(target, value: nil, state: &state)
            }
            controls.append(Control(isLoop: true, labels: labels))
            let fallsThrough = replay(body, state: &state)
            let exits = controls.removeLast()
            var backEdges = exits.continues + (fallsThrough ? [state] : [])
            for index in backEdges.indices {
                if let increment {
                    replay(increment, state: &backEdges[index])
                }
                if kind == "do_statement", let condition {
                    replay(condition, state: &backEdges[index])
                }
            }
            let updates = backEdges.map { $0.filter { $0.key.scope.contains(start) } }
            let next = joined([entry, incoming] + updates, at: start)
            if next == entry {
                let breaks = exits.breaks.map { $0.filter { $0.key.scope.contains(start) } }
                return (entry, joined([incoming] + updates + breaks, at: start))
            }
            entry = next
        }
    }

    @discardableResult
    private mutating func replay(_ node: SyntaxNode, state: inout State) -> Bool {
        reached.insert(node.id)
        defer {
            if observedLeaves.contains(node.id) {
                observedValues[node.id] = flow.callbackValue(of: node) { state[$0] }
            }
        }
        guard !ScriptReceiverFlow.callables.contains(node.kind) else { return true }
        switch node.kind {
        case let kind where Self.loops.contains(kind):
            replayNestedLoop(node, labels: [], state: &state)
            return true
        case "labeled_statement":
            return replayLabel(node, state: &state)
        case "break_statement", "continue_statement":
            return replayTransfer(node, state: state)
        default:
            return replayExpressionOrSuite(node, state: &state)
        }
    }

    static let loops = ["for_statement", "while_statement", "for_in_statement", "do_statement"]

    private mutating func replayNestedLoop(_ node: SyntaxNode, labels: Set<String>, state: inout State) {
        if let before = node.firstChild(fieldName: "initializer") ?? node.firstChild(fieldName: "right") {
            replay(before, state: &state)
        }
        state = replayLoop(node, incoming: state, labels: labels).exit
    }

    static func labeledBody(of node: SyntaxNode) -> (body: SyntaxNode, names: Set<String>, statements: Set<StableID>) {
        var labels: Set<String> = []
        var statements: Set<StableID> = []
        var body = node
        while body.kind == "labeled_statement",
              let label = body.firstChild(fieldName: "label"), let child = body.firstChild(fieldName: "body")
        {
            statements.insert(body.id)
            labels.insert(label.text)
            body = child
        }
        return (body, labels, statements)
    }

    private mutating func replayLabel(_ node: SyntaxNode, state: inout State) -> Bool {
        let (body, labels, statements) = Self.labeledBody(of: node)
        reached.formUnion(statements)
        guard body.id != node.id else { return true }
        if Self.loops.contains(body.kind) {
            reached.insert(body.id)
            replayNestedLoop(body, labels: labels, state: &state)
            return true
        }
        controls.append(Control(isLoop: false, labels: labels))
        let fallsThrough = replay(body, state: &state)
        let stopped = controls.removeLast().breaks
        let paths = stopped + (fallsThrough ? [state] : [])
        guard !paths.isEmpty else { return false }
        state = joined(paths, at: body.range.start.utf16Offset)
        return true
    }

    private mutating func replayTransfer(_ node: SyntaxNode, state: State) -> Bool {
        let breaking = node.kind == "break_statement"
        let label = node.firstChild(fieldName: "label")?.text
        guard let index = controls.lastIndex(where: { control in
            if let label {
                return control.labels.contains(label) && (breaking || control.isLoop)
            }
            return control.isLoop || breaking && control.isSwitch
        }) else { return false }
        if breaking {
            controls[index].breaks.append(state)
        } else {
            controls[index].continues.append(state)
        }
        return false
    }

    private mutating func replayExpressionOrSuite(_ node: SyntaxNode, state: inout State) -> Bool {
        if ScriptReceiverFlow.logicalOperator(node) != nil, let target = node.firstChild(fieldName: "left"),
           let value = node.firstChild(fieldName: "right")
        {
            guard replay(target, state: &state) else { return false }
            let taken = flow.logicalAssignmentTaken(node) { state[$0] }
            if taken != false {
                var assigned = state
                if replay(value, state: &assigned) {
                    assign(target, value: value, state: &assigned)
                    state = taken == true ? assigned : joined([state, assigned], at: target.range.end.utf16Offset)
                } else if taken == true {
                    return false
                }
            }
            return true
        }
        let branches = ScriptReceiverFlow.branches(of: node)
        if !branches.isEmpty {
            return replayBranches(of: node, branches: branches, state: &state)
        }
        if ScriptReceiverFlow.isInvocation(node) {
            return replayInvocation(node, state: &state)
        }
        for child in node.children where child.isNamed {
            if !replay(child, state: &state) {
                return false
            }
        }
        let (target, value) = ScriptReceiverFlow.writtenValue(of: node)
        if let target {
            assign(target, value: value, operation: node, state: &state)
        }
        return node.kind != "return_statement" && node.kind != "throw_statement"
    }

    private mutating func replayInvocation(_ node: SyntaxNode, state: inout State) -> Bool {
        let callee = node.firstChild(fieldName: "function")?.id
        let operands = ScriptReceiverFlow.invocationArguments(in: node)
        let argumentIDs = Set(operands.map(\.id))
        let spread = operands.contains { $0.kind == "spread_element" }
        var arguments = ScriptReceiverFlow.leadingArguments(in: node)
        var snapshots = arguments.map {
            ScriptInvocationEffects.PatternValue(callback: $0, hint: .init(), presence: .defined)
        }
        var direct = ScriptCallbackValue()
        let receiver = flow.hasAsyncIterators ? ScriptReceiverFlow.iteratorReceiver(in: node) : nil
        var iterator: ScriptCallbackValue?
        var possible: Set<StableID> = []
        for operand in ScriptReceiverFlow.invocationOperands(in: node) {
            let value: ScriptCallbackValue
            if !spread, argumentIDs.contains(operand.id), flow.isGeneratorTarget(direct) {
                guard let snapshot = replayArgument(operand, state: &state) else { return false }
                snapshots.append(snapshot)
                value = snapshot.callback
            } else {
                guard replay(operand, state: &state) else { return false }
                value = flow.callbackValue(of: operand) { state[$0] }
            }
            if operand.id == callee {
                direct = value
                if let receiver {
                    iterator = flow.callbackValue(of: receiver) { state[$0] }
                }
            }
            if argumentIDs.contains(operand.id) {
                arguments.append(value)
            }
            if operand.fieldName != "constructor" {
                possible.formUnion(value.targets)
            }
        }
        calls[node.id, default: []].formUnion(possible)
        let closures = possible.compactMap { flow.callableNodes[$0] }
        let position = node.range.start.utf16Offset
        let effects = flow.invocationWrites(
            of: node,
            closures: closures,
            direct: direct,
            arguments: arguments,
            generatorArguments: snapshots,
            iterator: iterator,
            overriding: state
        )
        invocationMutations.formUnion(effects.writes)
        let writes = Dictionary(grouping: effects.writes, by: \.location)
        for (location, mutations) in writes {
            if mutations.count == 1, let write = mutations.first, effects.definite.contains(write.site) {
                state[location] = write.callback
            } else {
                let previous = state[location] ?? flow.binding(location.name, at: position, in: location.scope)?
                    .scriptCallback ?? ScriptCallbackValue()
                state[location] = mutations.reduce(previous) { $0.joined(with: $1.callback) }
            }
        }
        return true
    }

    private mutating func replayArgument(
        _ operand: SyntaxNode, state: inout State
    ) -> ScriptInvocationEffects.PatternValue? {
        let leaves = ScriptInvocationEffects.patternValueLeaves(of: operand)
        let previous = observedLeaves
        observedLeaves.formUnion(leaves)
        defer {
            observedLeaves = previous
            for id in leaves.subtracting(previous) {
                observedValues.removeValue(forKey: id)
            }
        }
        guard replay(operand, state: &state) else { return nil }
        let values = observedValues
        var effects = ScriptInvocationEffects(flow: flow, node: operand)
        return effects.argumentSnapshot(of: operand) { values[$0.id] ?? .init() }
    }

    private mutating func replayBranches(of node: SyntaxNode, branches: [SyntaxNode], state: inout State) -> Bool {
        let branchIDs = Set(branches.map(\.id))
        let finalizer = node.firstChild(fieldName: "finalizer")
        for child in node.children where child.isNamed && !branchIDs.contains(child.id) && child.id != finalizer?.id {
            if !replay(child, state: &state) {
                return false
            }
        }
        let isSwitch = node.kind == "switch_statement"
        if isSwitch {
            controls.append(Control(isLoop: false, isSwitch: true))
        }
        var outputs = branches.compactMap { branch -> State? in
            var branchState = state
            return replay(branch, state: &branchState) ? branchState : nil
        }
        if isSwitch {
            outputs.append(contentsOf: controls.removeLast().breaks)
        }
        if branches.count == 1 || node.kind != "if_statement" && node.kind != "ternary_expression" {
            outputs.append(state)
        }
        guard !outputs.isEmpty else { return false }
        state = joined(outputs, at: node.range.start.utf16Offset)
        return finalizer.map { replay($0, state: &state) } ?? true
    }

    private func assign(
        _ target: SyntaxNode, value: SyntaxNode?, operation: SyntaxNode? = nil, state: inout State
    ) {
        let position = target.range.start.utf16Offset
        let assigned = target.kind == "identifier"
            ? flow.callbackValue(of: value, overriding: { state[$0] }) : ScriptCallbackValue()
        for name in ScriptReceiverFlow.names(in: target) {
            if let binding = flow.binding(name, at: position), let scope = binding.scriptScope {
                let location = Location(name: name, scope: scope)
                let old = state[location] ?? binding.scriptCallback
                let taken = operation == nil ? true : operation.flatMap { ScriptReceiverFlow.assignmentTaken(
                    $0,
                    old: old
                ) }
                if taken != false {
                    state[location] = taken == true ? assigned : old.joined(with: assigned)
                }
            }
        }
    }

    private func joined(_ paths: [State], at position: Int) -> State {
        let locations = Set(paths.flatMap(\.keys))
        return Dictionary(uniqueKeysWithValues: locations.map { location in
            let before = flow.binding(location.name, at: position, in: location.scope)?.scriptCallback
                ?? ScriptCallbackValue()
            let values = paths.map { $0[location] ?? before }
            let value = values.dropFirst().reduce(values.first ?? before) { $0.joined(with: $1) }
            return (location, value)
        })
    }
}
