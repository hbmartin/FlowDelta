extension ScriptReceiverFlow {
    struct Location: Hashable {
        let name: String
        let scope: Range<Int>
    }

    struct Value {
        let hint: ReceiverTypeHint
        let callables: Set<StableID>
    }

    /// Writes that can change an existing lexical binding. Property mutation does not rebind its receiver.
    private struct Mutation {
        let location: Location
        let hint: ReceiverTypeHint
    }

    private func mutations(in roots: [SyntaxNode], reached: Set<StableID>? = nil)
        -> (writes: [Mutation], unreachableCalls: Set<StableID>)
    {
        var pending = roots.map { ($0, true) }
        var visitedClosures: Set<StableID> = []
        var result: [Mutation] = []
        var unreachable: Set<StableID> = []
        while let (node, inLoop) = pending.popLast() {
            guard !Self.callables.contains(node.kind) else { continue }
            let active = !inLoop || reached?.contains(node.id) != false
            pending.append(contentsOf: node.children.filter(\.isNamed).map { ($0, inLoop) })
            if node.kind == "call_expression" {
                if active {
                    for closure in callbacks(in: node) where visitedClosures.insert(closure.id).inserted {
                        if let body = closure.firstChild(fieldName: "body") {
                            pending.append((body, false))
                        }
                    }
                } else {
                    unreachable.insert(node.id)
                }
            }
            if active {
                result.append(contentsOf: writes(at: node))
            }
        }
        return (result, unreachable)
    }

    private func writes(at node: SyntaxNode) -> [Mutation] {
        let (target, value) = Self.writtenValue(of: node)
        guard let target else { return [] }
        let hint = target.kind == "identifier" ? literal(value) : ReceiverTypeHint()
        let position = target.range.start.utf16Offset
        return Self.names(in: target).compactMap { name in
            binding(name, at: position)?.scriptScope.map { scope in
                Mutation(location: Location(name: name, scope: scope), hint: hint)
            }
        }
    }

    static func writtenValue(of node: SyntaxNode) -> (SyntaxNode?, SyntaxNode?) {
        switch node.kind {
        case "assignment_expression":
            (node.firstChild(fieldName: "left"), node.firstChild(fieldName: "right"))
        case "augmented_assignment_expression", "update_expression", "for_in_statement":
            (node.firstChild(fieldName: "left") ?? node.firstChild(fieldName: "argument"), nil)
        case "variable_declarator":
            if let value = node.firstChild(fieldName: "value") {
                (node.firstChild(fieldName: "name"), value)
            } else {
                (nil, nil)
            }
        default:
            (nil, nil)
        }
    }

    mutating func prepareLoop(_ node: SyntaxNode, in context: Context) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let condition = node.firstChild(fieldName: "condition")
        let bodyStart = body.range.start.utf16Offset
        let start = min(condition?.range.start.utf16Offset ?? bodyStart, bodyStart)
        let roots = [body, condition, node.firstChild(fieldName: "increment")].compactMap(\.self)
        var replay = ScriptLoopCallbacks(flow: self)
        let entry = replay.replayLoop(node, incoming: [:]).entry
        for (call, targets) in replay.calls {
            loopCallTargets[call, default: []].formUnion(targets)
        }
        let effects = mutations(in: roots, reached: replay.reached)
        unreachableLoopCalls.formUnion(effects.unreachableCalls)
        let byLocation = Dictionary(grouping: effects.writes, by: \.location)
        let locations = Set(byLocation.keys).union(entry.keys)
        for location in locations where location.scope.contains(start) {
            guard let incoming = binding(location.name, at: start, in: location.scope) else { continue }
            let changes = byLocation[location] ?? []
            let invalidated = changes.contains { $0.hint == ReceiverTypeHint() || $0.hint != incoming.hint }
            let targets = entry[location] ?? incoming.scriptCallables
            guard invalidated || targets != incoming.scriptCallables else { continue }
            let end = min(
                location.scope.upperBound,
                context.callable.upperBound,
                node.range.end.utf16Offset,
                context.branch?.upperBound ?? context.callable.upperBound
            )
            MemberReceiverBindings.addBinding(
                location.name,
                hint: invalidated ? assignedHint(ReceiverTypeHint(), to: location) : incoming.hint,
                evidence: invalidated ? .known : incoming.evidence,
                in: start ..< max(start, end),
                scriptScope: location.scope,
                scriptCallables: targets,
                into: &bindings
            )
        }
    }

    mutating func applyCallbackEffects(of node: SyntaxNode, in context: Context) {
        let call = node.range.utf16Range
        var captures: Set<Location> = []
        for closure in callbacks(in: node) {
            guard let body = closure.firstChild(fieldName: "body") else { continue }
            let declaration = closure.range.start.utf16Offset
            let locations = mutations(in: [body]).writes.map(\.location)
            captures.formUnion(locations.filter {
                $0.scope.contains(declaration) && $0.scope.contains(call.lowerBound)
                    && binding($0.name, at: call.lowerBound, in: $0.scope) != nil
            })
        }
        for location in captures {
            let hint = assignedHint(ReceiverTypeHint(), to: location)
            apply(location.name, hint: hint, from: call.upperBound, scope: location.scope, in: context)
        }
    }

    func callbacks(in call: SyntaxNode) -> [SyntaxNode] {
        guard !unreachableLoopCalls.contains(call.id) else { return [] }
        let direct = Self.callbackOperands(in: call).reduce(into: Set<StableID>()) {
            $0.formUnion(callbackTargets(of: $1))
        }
        return direct.union(loopCallTargets[call.id] ?? []).compactMap { callableNodes[$0] }
    }

    static func callbackOperands(in call: SyntaxNode) -> [SyntaxNode] {
        let arguments = call.firstChild(fieldName: "arguments")?.children.filter(\.isNamed) ?? []
        return arguments + (call.firstChild(fieldName: "function").map { [$0] } ?? [])
    }

    static func callbackOperand(_ value: SyntaxNode?) -> SyntaxNode? {
        guard var value else { return nil }
        while ["parenthesized_expression", "as_expression", "satisfies_expression"].contains(value.kind),
              let operand = value.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
        {
            value = operand
        }
        return value
    }

    func callbackTargets(of value: SyntaxNode?) -> Set<StableID> {
        guard let value = Self.callbackOperand(value) else { return [] }
        if Self.callables.contains(value.kind) {
            return [value.id]
        }
        guard value.kind == "identifier" else { return [] }
        return binding(value.text, at: value.range.start.utf16Offset)?.scriptCallables ?? []
    }
}
