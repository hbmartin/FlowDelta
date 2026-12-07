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
    struct Mutation: Hashable {
        let location: Location
        let hint: ReceiverTypeHint
        let callback: ScriptCallbackValue
        let site: StableID
    }

    private func loopWrites(in roots: [SyntaxNode], reached: Set<StableID>)
        -> (writes: [Mutation], unreachableCalls: Set<StableID>)
    {
        var pending = roots
        var result: [Mutation] = []
        var unreachable: Set<StableID> = []
        while let node = pending.popLast() {
            guard !Self.callables.contains(node.kind) else { continue }
            pending.append(contentsOf: node.children.filter(\.isNamed))
            if reached.contains(node.id) {
                result.append(contentsOf: writes(at: node))
            } else if Self.isInvocation(node) {
                unreachable.insert(node.id)
            }
        }
        return (result, unreachable)
    }

    func writes(
        at node: SyntaxNode, overriding: (Location) -> ScriptCallbackValue? = { _ in nil }
    ) -> [Mutation] {
        let (target, value) = Self.writtenValue(of: node)
        guard let target else { return [] }
        let hint = target.kind == "identifier" ? literal(value) : ReceiverTypeHint()
        let position = target.range.start.utf16Offset
        return Self.names(in: target).compactMap { name in
            binding(name, at: position)?.scriptScope.map { scope in
                Mutation(
                    location: Location(name: name, scope: scope),
                    hint: hint,
                    callback: target.kind == "identifier"
                        ? callbackValue(of: value, overriding: overriding) : ScriptCallbackValue(),
                    site: node.id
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
        let effects = loopWrites(in: roots, reached: replay.reached)
        unreachableLoopCalls.formUnion(effects.unreachableCalls)
        let byLocation = Dictionary(grouping: effects.writes + Array(replay.invocationMutations), by: \.location)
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

    func invocationWrites(
        of node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue? = nil,
        arguments: [ScriptCallbackValue]? = nil,
        overriding: [Location: ScriptCallbackValue] = [:]
    ) -> (writes: [Mutation], definite: Set<StableID>) {
        guard !closures.isEmpty else { return ([], []) }
        var replay = ScriptInvocationEffects(flow: self, node: node)
        let callee = direct ?? callbackValue(of: node.firstChild(fieldName: "function"))
        let operands = Self.invocationArguments(in: node)
        let passed = operands.contains { $0.kind == "spread_element" } ? nil
            : arguments ?? Self.leadingArguments(in: node) + operands.map {
                callbackValue(of: $0, overriding: { overriding[$0] })
            }
        return replay.effects(
            of: node,
            closures: closures.sorted { $0.id < $1.id },
            direct: callee,
            arguments: passed,
            overriding: overriding
        )
    }

    func promiseExecutor(in node: SyntaxNode, closures: [SyntaxNode]) -> SyntaxNode? {
        guard node.kind == "new_expression", let constructor = node.firstChild(fieldName: "constructor"),
              constructor.kind == "identifier", constructor.text == "Promise", !fileNames.contains("Promise"),
              binding("Promise", at: constructor.range.start.utf16Offset) == nil,
              closures.count == 1, let closure = closures.first,
              Self.callbackOperands(in: node).first.flatMap(Self.callbackOperand)?.id == closure.id
        else { return nil }
        return closure
    }

    func capturedCallback(at location: Location, from start: Int, through end: Int) -> ScriptCallbackValue? {
        guard location.scope.contains(start) else { return nil }
        let position = location.scope.contains(end) ? end : start
        return binding(location.name, at: position, in: location.scope)?.scriptCallback
    }

    func callbackParameters(
        for closure: SyntaxNode, arguments: [ScriptCallbackValue]?
    ) -> [Location: ScriptCallbackValue]? {
        guard let arguments, let body = closure.firstChild(fieldName: "body") else { return nil }
        let parameters = closure.firstChild(fieldName: "parameters")?.children
            .filter { $0.isNamed && !$0.kind.hasSuffix("comment") }
            ?? closure.firstChild(fieldName: "parameter").map { [$0] } ?? []
        var bindings: [Location: ScriptCallbackValue] = [:]
        for (index, parameter) in parameters.enumerated() {
            let pattern = parameter.firstChild(fieldName: "pattern") ?? parameter
            guard pattern.kind == "identifier", parameter.firstChild(fieldName: "value") == nil else { return nil }
            let location = Location(name: pattern.text, scope: body.range.utf16Range)
            bindings[location] = index < arguments.count ? arguments[index] : ScriptCallbackValue(truth: .nullish)
        }
        if !bindings.isEmpty {
            for declaration in body.children where declaration.kind == "function_declaration"
                || declaration.kind == "generator_function_declaration"
            {
                if let name = declaration.firstChild(fieldName: "name")?.text {
                    let location = Location(name: name, scope: body.range.utf16Range)
                    if bindings[location] != nil {
                        bindings[location] = ScriptCallbackValue(targets: [declaration.id], truth: .truthy)
                    }
                }
            }
        }
        return bindings
    }

    func readsImplicitArguments(in closure: SyntaxNode) -> Bool {
        guard closure.kind != "arrow_function", let body = closure.firstChild(fieldName: "body") else {
            return false
        }
        var pending = [body]
        while let node = pending.popLast() {
            if Self.callables.contains(node.kind), node.kind != "arrow_function" {
                continue
            }
            if node.kind == "identifier", node.text == "arguments" {
                let position = node.range.start.utf16Offset
                if binding(node.text, at: position)?.scriptScope?.lowerBound ?? -1 < body.range.start.utf16Offset {
                    return true
                }
            }
            pending.append(contentsOf: node.children.filter(\.isNamed))
        }
        return false
    }

    func isImmediatelyWritable(
        _ target: SyntaxNode, from offset: Int, initialized: Set<Location>
    ) -> Bool {
        guard let scope = binding(target.text, at: target.range.start.utf16Offset)?.scriptScope else { return false }
        let location = Location(name: target.text, scope: scope)
        return !immutableLocations.contains(location)
            && (initialized.contains(location) || (lexicalInitializations[location] ?? 0) <= offset)
    }

    func completesImmediately(_ node: SyntaxNode) -> Bool {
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

    /// Evaluate the function or constructor before operands in its argument list.
    static func invocationOperands(in call: SyntaxNode) -> [SyntaxNode] {
        call.children.filter { $0.isNamed && !$0.kind.hasSuffix("comment") }.flatMap { child in
            child.fieldName == "arguments" ? invocationArguments(in: call) : [child]
        }
    }

    static func invocationArguments(in call: SyntaxNode) -> [SyntaxNode] {
        guard let arguments = call.firstChild(fieldName: "arguments") else { return [] }
        if arguments.kind == "template_string" {
            return arguments.children.filter { $0.kind == "template_substitution" }.flatMap {
                $0.children.filter { $0.isNamed && !$0.kind.hasSuffix("comment") }
            }
        }
        return arguments.children.filter { $0.isNamed && !$0.kind.hasSuffix("comment") }
    }

    /// The template object exists even for an empty literal and precedes all substitutions.
    static func leadingArguments(in call: SyntaxNode) -> [ScriptCallbackValue] {
        call.firstChild(fieldName: "arguments")?.kind == "template_string"
            ? [ScriptCallbackValue(truth: .truthy)] : []
    }

    static func callbackOperands(in call: SyntaxNode) -> [SyntaxNode] {
        invocationArguments(in: call) + (call.firstChild(fieldName: "function").map { [$0] } ?? [])
    }

    /// Finds the call producing an awaited or returned value. Earlier sequence operands still execute.
    static func resultCall(in expression: SyntaxNode) -> SyntaxNode? {
        let value = resultOperand(in: expression)
        return value?.kind == "call_expression" ? value : nil
    }

    static func resultOperand(in expression: SyntaxNode) -> SyntaxNode? {
        var value = callbackOperand(expression)
        while let sequence = value, sequence.kind == "sequence_expression" {
            value = callbackOperand(sequence.children.last { $0.isNamed && !$0.kind.hasSuffix("comment") })
        }
        return value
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
