/// Computes the callable targets that can reach calls on any loop iteration.
struct ScriptLoopCallbacks {
    typealias Location = ScriptReceiverFlow.Location
    typealias State = [Location: Set<StableID>]

    struct Control {
        let isLoop: Bool
        var breaks: [State] = []
        var continues: [State] = []
    }

    let flow: ScriptReceiverFlow
    var calls: [StableID: Set<StableID>] = [:]
    var reached: Set<StableID> = []
    var controls: [Control] = []

    mutating func replayLoop(_ node: SyntaxNode, incoming: State) -> (entry: State, exit: State) {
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
                assign(target, value: nil, state: &state)
            }
            controls.append(Control(isLoop: true))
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
        guard !ScriptReceiverFlow.callables.contains(node.kind) else { return true }
        switch node.kind {
        case "for_statement", "while_statement", "for_in_statement", "do_statement":
            if let before = node.firstChild(fieldName: "initializer") ?? node.firstChild(fieldName: "right") {
                replay(before, state: &state)
            }
            state = replayLoop(node, incoming: state).exit
            return true
        case "break_statement", "continue_statement":
            return replayTransfer(node, state: state)
        default:
            return replayExpressionOrSuite(node, state: &state)
        }
    }

    private mutating func replayTransfer(_ node: SyntaxNode, state: State) -> Bool {
        // Labeled transfers can leave a different enclosing region.
        guard node.firstChild(fieldName: "label") == nil else { return true }
        if node.kind == "break_statement", let index = controls.indices.last {
            controls[index].breaks.append(state)
        } else if let index = controls.lastIndex(where: \.isLoop) {
            controls[index].continues.append(state)
        }
        return false
    }

    private mutating func replayExpressionOrSuite(_ node: SyntaxNode, state: inout State) -> Bool {
        let branches = ScriptReceiverFlow.branches(of: node)
        if !branches.isEmpty {
            return replayBranches(of: node, branches: branches, state: &state)
        }
        for child in node.children where child.isNamed {
            if !replay(child, state: &state) {
                return false
            }
        }
        let (target, value) = ScriptReceiverFlow.writtenValue(of: node)
        if let target {
            assign(target, value: value, state: &state)
        }
        if node.kind == "call_expression" {
            for operand in ScriptReceiverFlow.callbackOperands(in: node) {
                calls[node.id, default: []].formUnion(targets(of: operand, in: state))
            }
        }
        return node.kind != "return_statement" && node.kind != "throw_statement"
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
            controls.append(Control(isLoop: false))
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

    private func assign(_ target: SyntaxNode, value: SyntaxNode?, state: inout State) {
        let position = target.range.start.utf16Offset
        let assigned = target.kind == "identifier" ? targets(of: value, in: state) : []
        for name in ScriptReceiverFlow.names(in: target) {
            if let scope = flow.binding(name, at: position)?.scriptScope {
                state[Location(name: name, scope: scope)] = assigned
            }
        }
    }

    private func targets(of value: SyntaxNode?, in state: State) -> Set<StableID> {
        guard let operand = ScriptReceiverFlow.callbackOperand(value) else { return [] }
        if ScriptReceiverFlow.callables.contains(operand.kind) {
            return [operand.id]
        }
        guard operand.kind == "identifier",
              let binding = flow.binding(operand.text, at: operand.range.start.utf16Offset),
              let scope = binding.scriptScope
        else { return [] }
        return state[Location(name: operand.text, scope: scope)] ?? binding.scriptCallables
    }

    private func joined(_ paths: [State], at position: Int) -> State {
        let locations = Set(paths.flatMap(\.keys))
        return Dictionary(uniqueKeysWithValues: locations.map { location in
            let before = flow.binding(location.name, at: position, in: location.scope)?.scriptCallables ?? []
            let targets = paths.reduce(into: Set<StableID>()) { $0.formUnion($1[location] ?? before) }
            return (location, targets)
        })
    }
}
