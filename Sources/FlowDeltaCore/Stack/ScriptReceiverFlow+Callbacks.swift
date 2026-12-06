/// The possible function identities at a binding and facts common to all its values.
struct ScriptCallbackValue: Hashable, Sendable {
    enum Truth: Hashable, Sendable {
        case truthy, falsy, nullish, unknown
    }

    var targets: Set<StableID> = []
    var truth: Truth = .unknown

    func joined(with other: Self) -> Self {
        Self(targets: targets.union(other.targets), truth: truth == other.truth ? truth : .unknown)
    }
}

extension ScriptReceiverFlow {
    struct Location: Hashable {
        let name: String
        let scope: Range<Int>
    }

    struct Value {
        let hint: ReceiverTypeHint
        let callback: ScriptCallbackValue
    }

    /// Writes that can change an existing lexical binding. Property mutation does not rebind its receiver.
    struct Mutation {
        let location: Location
        let hint: ReceiverTypeHint
        let callback: ScriptCallbackValue
        let site: StableID
        let range: Range<Int>
    }

    private func mutations(in roots: [SyntaxNode], reached: Set<StableID>? = nil)
        -> (writes: [Mutation], unreachableCalls: Set<StableID>)
    {
        var pending: [(SyntaxNode, Bool, Range<Int>?)] = roots.map { ($0, true, nil) }
        var visitedClosures: Set<StableID> = []
        var result: [Mutation] = []
        var unreachable: Set<StableID> = []
        while let (node, inLoop, suspension) = pending.popLast() {
            let range = node.range.utf16Range
            guard !Self.callables.contains(node.kind), range.lowerBound < (suspension?.upperBound ?? Int.max),
                  !skippedLogicalRights.contains(node.id) || inLoop && reached != nil
            else { continue }
            let active = (!inLoop || reached?.contains(node.id) != false)
                && Self.runsBeforeSuspension(range, suspension: suspension)
            pending.append(contentsOf: node.children.filter(\.isNamed).map { ($0, inLoop, suspension) })
            if Self.isInvocation(node) {
                if active {
                    for closure in callbacks(in: node) where visitedClosures.insert(closure.id).inserted {
                        if let body = closure.firstChild(fieldName: "body") {
                            let execution = executor(in: node, closures: [closure])
                            if execution?.generator != true {
                                pending.append((body, false, execution?.suspension))
                            }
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
                Mutation(
                    location: Location(name: name, scope: scope),
                    hint: hint,
                    callback: target.kind == "identifier" ? callbackValue(of: value) : ScriptCallbackValue(),
                    site: node.id,
                    range: node.range.utf16Range
                )
            }
        }
    }

    static func writtenValue(of node: SyntaxNode) -> (SyntaxNode?, SyntaxNode?) {
        switch node.kind {
        case "assignment_expression":
            (node.firstChild(fieldName: "left"), node.firstChild(fieldName: "right"))
        case "augmented_assignment_expression" where logicalOperator(node) != nil:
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
        let target = node.kind == "for_in_statement" ? node.firstChild(fieldName: "left") : nil
        let roots = [body, condition, node.firstChild(fieldName: "increment"), target].compactMap(\.self)
        var replay = ScriptLoopCallbacks(flow: self)
        let entry = replay.replayLoop(node, incoming: [:], labels: loopLabels[node.id] ?? []).entry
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
            let callback = entry[location] ?? incoming.scriptCallback
            guard invalidated || callback != incoming.scriptCallback else { continue }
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
                scriptCallback: callback,
                into: &bindings
            )
        }
    }

    mutating func applyCallbackEffects(of node: SyntaxNode, in context: Context) {
        let call = node.range.utf16Range
        let closures = callbacks(in: node)
        let effects = invocationWrites(of: node, closures: closures)
        let byLocation = Dictionary(grouping: effects.writes, by: \.location)
        let definite = effects.definite
        for (location, writes) in byLocation {
            guard let incoming = binding(location.name, at: call.lowerBound, in: location.scope) else { continue }
            let exact = writes.count == 1 && definite.contains(writes[0].site)
            let hint = assignedHint(exact ? writes[0].hint : ReceiverTypeHint(), to: location)
            let callback = exact ? writes[0].callback
                : writes.reduce(incoming.scriptCallback) { $0.joined(with: $1.callback) }
            apply(
                location.name,
                hint: hint,
                callback: callback,
                from: call.upperBound,
                scope: location.scope,
                in: context
            )
        }
    }

    func callbackWrites(_ closures: [SyntaxNode], at position: Int) -> [Mutation] {
        closures.flatMap { closure -> [Mutation] in
            guard let body = closure.firstChild(fieldName: "body") else { return [] }
            let declaration = closure.range.start.utf16Offset
            return mutations(in: [body]).writes.filter {
                $0.location.scope.contains(declaration) && $0.location.scope.contains(position)
            }
        }
    }

    func invocationWrites(
        of node: SyntaxNode, closures: [SyntaxNode]
    ) -> (writes: [Mutation], definite: Set<StableID>) {
        let offset = node.range.start.utf16Offset
        guard let executor = executor(in: node, closures: closures) else {
            return (callbackWrites(closures, at: offset), [])
        }
        guard !executor.generator else { return ([], []) }
        let writes = callbackWrites(closures, at: offset)
        let immediate = writes.filter { Self.runsBeforeSuspension($0.range, suspension: executor.suspension) }
        return (immediate, executor.definite)
    }

    private func executor(in node: SyntaxNode, closures: [SyntaxNode])
        -> (generator: Bool, suspension: Range<Int>?, definite: Set<StableID>)?
    {
        guard node.kind == "new_expression", let constructor = node.firstChild(fieldName: "constructor"),
              constructor.kind == "identifier", constructor.text == "Promise", !fileNames.contains("Promise"),
              binding("Promise", at: constructor.range.start.utf16Offset) == nil,
              closures.count == 1, let closure = closures.first,
              let body = closure.firstChild(fieldName: "body"),
              Self.callbackOperands(in: node).first.flatMap(Self.callbackOperand)?.id == closure.id
        else { return nil }
        if closure.kind.contains("generator") {
            return (true, nil, [])
        }
        var suspension: Range<Int>?
        var definite: Set<StableID> = []
        var uninterrupted = true
        let statements = body.kind == "statement_block" ? body.children.filter(\.isNamed) : [body]
        for statement in statements where !statement.kind.hasSuffix("comment") {
            let expression = statement.kind == "expression_statement"
                ? statement.children.first(where: \.isNamed) ?? statement : statement
            if let awaitNode = Self.unconditionalAwait(in: expression) {
                suspension = awaitNode.range.utf16Range
                break
            }
            if uninterrupted, expression.kind == "assignment_expression",
               let left = expression.firstChild(fieldName: "left"), left.kind == "identifier",
               let right = expression.firstChild(fieldName: "right"),
               isImmediatelyWritable(left, from: node.range.start.utf16Offset), completesImmediately(right)
            {
                definite.insert(expression.id)
            } else {
                uninterrupted = false
            }
        }
        return (false, suspension, definite)
    }

    /// A write inside the operand of await runs before the enclosing await expression suspends.
    private static func runsBeforeSuspension(_ range: Range<Int>, suspension: Range<Int>?) -> Bool {
        guard let suspension else { return true }
        return range.upperBound <= suspension.lowerBound
            || range.lowerBound > suspension.lowerBound && range.upperBound <= suspension.upperBound
    }

    /// Walk operands evaluated on every straight-line path. A conditional or optional operand may never run.
    private static func unconditionalAwait(in node: SyntaxNode) -> SyntaxNode? {
        if node.kind == "await_expression" {
            return node
        }
        let children: [SyntaxNode]
        switch node.kind {
        case "ternary_expression", "if_statement":
            children = [node.firstChild(fieldName: "condition")].compactMap(\.self)
        case "binary_expression" where ["&&", "||", "??"].contains(node.firstChild(fieldName: "operator")?.text ?? ""):
            children = [node.firstChild(fieldName: "left")].compactMap(\.self)
        case "augmented_assignment_expression" where logicalOperator(node) != nil:
            children = [node.firstChild(fieldName: "left")].compactMap(\.self)
        case "call_expression", "subscript_expression", "member_expression":
            if node.children.contains(where: { $0.kind == "optional_chain" }) {
                children = [node.firstChild(fieldName: "function") ?? node.firstChild(fieldName: "object")]
                    .compactMap(\.self)
            } else {
                children = node.children.filter(\.isNamed)
            }
        case "assignment_expression", "augmented_assignment_expression", "binary_expression", "unary_expression",
             "parenthesized_expression", "as_expression", "satisfies_expression", "array", "spread_element",
             "sequence_expression", "variable_declarator", "lexical_declaration", "variable_declaration",
             "return_statement", "throw_statement", "arguments", "new_expression":
            children = node.children.filter(\.isNamed)
        default:
            return nil
        }
        return children.lazy.compactMap(unconditionalAwait).first
    }

    private func isImmediatelyWritable(_ target: SyntaxNode, from offset: Int) -> Bool {
        guard let scope = binding(target.text, at: target.range.start.utf16Offset)?.scriptScope else { return false }
        let location = Location(name: target.text, scope: scope)
        return !immutableLocations.contains(location) && (lexicalInitializations[location] ?? 0) <= offset
    }

    private func completesImmediately(_ node: SyntaxNode) -> Bool {
        guard let value = Self.callbackOperand(node) else { return false }
        if ["number", "string", "true", "false", "null", "arrow_function", "function_expression"].contains(value.kind) {
            return true
        }
        guard value.kind == "new_expression", let type = value.firstChild(fieldName: "constructor"),
              type.kind == "identifier",
              value.firstChild(fieldName: "arguments")?.children.contains(where: \.isNamed) != true,
              let declared = simpleConstructors[type.text], declared <= type.range.start.utf16Offset
        else { return false }
        return binding(type.text, at: type.range.start.utf16Offset) == nil
    }

    func logicalAssignmentTaken(
        _ node: SyntaxNode, overriding: (Location) -> ScriptCallbackValue? = { _ in nil }
    ) -> Bool? {
        guard let left = node.firstChild(fieldName: "left"), left.kind == "identifier",
              let binding = binding(left.text, at: left.range.end.utf16Offset), let scope = binding.scriptScope
        else { return nil }
        return Self.assignmentTaken(
            node,
            old: overriding(Location(name: left.text, scope: scope)) ?? binding.scriptCallback
        )
    }

    mutating func join(
        _ node: SyntaxNode,
        branches: [Range<Int>],
        hasFallthrough: Bool,
        at offset: Int?,
        _ context: Context,
        before: Int? = nil
    ) {
        let changes = branches.map { writes.removeValue(forKey: $0) ?? [:] }
        let locations = Set(changes.flatMap(\.keys))
        let start = before ?? (node.firstChild(fieldName: "condition") ?? node.firstChild(fieldName: "right"))?
            .range.end.utf16Offset ?? node.range.start.utf16Offset
        let end = offset ?? node.range.end.utf16Offset
        for location in locations where end < location.scope.upperBound {
            guard let incoming = binding(location.name, at: start, in: location.scope) else { continue }
            let initial = Value(hint: incoming.hint, callback: incoming.scriptCallback)
            var values = changes.map { $0[location] ?? initial }
            if hasFallthrough {
                values.append(initial)
            }
            let hints = Set(values.map(\.hint))
            let hint = hints.count == 1 ? hints.first ?? ReceiverTypeHint() : ReceiverTypeHint()
            let callbacks = values.map(\.callback)
            let callback = callbacks.dropFirst()
                .reduce(callbacks.first ?? ScriptCallbackValue()) { $0.joined(with: $1) }
            apply(
                location.name,
                hint: assignedHint(hint, to: location),
                callback: callback,
                from: end,
                scope: location.scope,
                in: context
            )
        }
    }

    func assignedHint(_ hint: ReceiverTypeHint, to location: Location) -> ReceiverTypeHint {
        hint == ReceiverTypeHint() ? declaredHints[location] ?? hint : hint
    }

    mutating func apply(
        _ name: String,
        hint: ReceiverTypeHint,
        evidence: Evidence = .known,
        callback: ScriptCallbackValue = ScriptCallbackValue(),
        from start: Int,
        scope: Range<Int>,
        in context: Context
    ) {
        if let branch = context.branch {
            writes[branch, default: [:]][Location(name: name, scope: scope)] = Value(hint: hint, callback: callback)
        }
        let end = min(scope.upperBound, context.callable.upperBound, context.branch?.upperBound ?? scope.upperBound)
        MemberReceiverBindings.addBinding(
            name,
            hint: hint,
            evidence: evidence,
            in: start ..< max(start, end),
            scriptScope: scope,
            scriptCallback: callback,
            into: &bindings
        )
    }

    static func isInvocation(_ node: SyntaxNode) -> Bool {
        node.kind == "call_expression" || node.kind == "new_expression"
    }

    static func logicalOperator(_ node: SyntaxNode) -> String? {
        let operation = node.firstChild(fieldName: "operator")?.text
            ?? node.children.first { ["??=", "||=", "&&="].contains($0.text) }?.text
        return operation.flatMap { ["??=", "||=", "&&="].contains($0) ? $0 : nil }
    }

    /// Whether a logical assignment writes its right operand, or needs both outcomes.
    static func assignmentTaken(_ node: SyntaxNode, old: ScriptCallbackValue) -> Bool? {
        guard let operation = logicalOperator(node) else { return true }
        guard old.truth != .unknown else { return nil }
        switch operation {
        case "??=": return old.truth == .nullish
        case "||=": return old.truth != .truthy
        default: return old.truth == .truthy
        }
    }

    func callbacks(in call: SyntaxNode) -> [SyntaxNode] {
        guard !unreachableLoopCalls.contains(call.id) else { return [] }
        let direct = Self.callbackOperands(in: call).reduce(into: Set<StableID>()) {
            $0.formUnion(callbackValue(of: $1).targets)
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

    func callbackValue(of value: SyntaxNode?, overriding: (Location) -> ScriptCallbackValue? = { _ in nil })
        -> ScriptCallbackValue
    {
        guard let value = Self.callbackOperand(value) else { return ScriptCallbackValue() }
        if Self.callables.contains(value.kind) {
            return ScriptCallbackValue(targets: [value.id], truth: .truthy)
        }
        switch value.kind {
        case "identifier", "undefined":
            if let binding = binding(value.text, at: value.range.start.utf16Offset), let scope = binding.scriptScope {
                return overriding(Location(name: value.text, scope: scope)) ?? binding.scriptCallback
            }
            return ScriptCallbackValue(truth: value.text == "undefined" && !fileNames.contains("undefined")
                ? .nullish : .unknown)
        case "null":
            return ScriptCallbackValue(truth: .nullish)
        case "false":
            return ScriptCallbackValue(truth: .falsy)
        case "true", "array", "object", "new_expression", "class":
            return ScriptCallbackValue(truth: .truthy)
        default:
            return ScriptCallbackValue()
        }
    }
}
