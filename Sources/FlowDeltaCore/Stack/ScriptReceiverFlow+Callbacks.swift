/// The possible function identities at a binding and facts common to all its values.
struct ScriptCallbackValue: Hashable, Sendable {
    enum Truth: Hashable, Sendable {
        case truthy, falsy, nullish, unknown
    }

    var targets: Set<StableID> = []
    var truth: Truth = .unknown
    var iterator: ScriptIteratorFact?
    var settlements: [ScriptInvocationEffects.Settlement]?
    /// Truth of alternatives whose settlement was not captured, when joined with a tracked promise.
    var untrackedTruth: [Truth] = []

    func joined(with other: Self) -> Self {
        let promises: [ScriptInvocationEffects.Settlement]?
        let untracked: [Truth]
        if settlements != nil || other.settlements != nil {
            promises = Self.union(settlements ?? [], other.settlements ?? [])
            untracked = Self.union(
                settlements == nil ? [truth] : untrackedTruth,
                other.settlements == nil ? [other.truth] : other.untrackedTruth
            )
        } else {
            promises = nil
            untracked = []
        }
        return Self(
            targets: targets.union(other.targets),
            truth: truth == other.truth ? truth : .unknown,
            iterator: ScriptIteratorFact.joined(iterator, other.iterator),
            settlements: promises,
            untrackedTruth: untracked
        )
    }

    private static func union<T: Hashable>(_ first: [T], _ second: [T]) -> [T] {
        var known = Set(first)
        return first + second.filter { known.insert($0).inserted }
    }
}

extension ScriptReceiverFlow {
    struct Location: Hashable, Sendable {
        let name: String
        let scope: Range<Int>
    }

    struct Value {
        let hint: ReceiverTypeHint
        let callback: ScriptCallbackValue
    }

    /// Writes that can change an existing lexical binding. Property mutation does not rebind its receiver.
    struct Mutation: Hashable, Sendable {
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
        consumeLoopSource(of: node, in: context)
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
            addBinding(
                location.name,
                hint: invalidated ? assignedHint(ReceiverTypeHint(), to: location) : incoming.hint,
                evidence: invalidated ? .known : incoming.evidence,
                in: start ..< max(start, end),
                scope: location.scope,
                scriptCallback: callback
            )
        }
    }

    mutating func finishAwait(_ node: SyntaxNode, in context: Context) {
        var writes = deferredWrites[context.callable] ?? []
        var requests: [Location: ScriptCallbackValue] = [:]
        for location in iteratorProgressLocations {
            if case let .progress(progress) = binding(
                location.name,
                at: node.range.end.utf16Offset,
                in: location.scope
            )?.scriptCallback.iterator {
                writes.formUnion(progress.deferred)
                // The request may reach its next yield while this await is outstanding.
                if case var .pending(pending) = progress, !pending.mayHaveSettled {
                    pending.mayHaveSettled = true
                    requests[location] = .init(truth: .truthy, iterator: .progress(.pending(pending)))
                }
            }
        }
        publishCallbackWrites(Array(writes), definite: [], after: node, in: context)
        // The request fact already describes both possible positions across this await. It was read
        // after the operand ran, so joining it with the pre-operand value could drop a queued close.
        for (location, callback) in requests {
            apply(
                location.name,
                hint: .init(),
                callback: callback,
                from: node.range.end.utf16Offset,
                scope: location.scope,
                in: context
            )
        }
        deferDetachedWrites(in: context)
    }

    /// Work scheduled before the operand can advance on this await. Work scheduled by the
    /// operand joins the existing queue after the await's own writes have been published.
    mutating func deferDetachedWrites(in context: Context) {
        if let detached = detachedAtAwait.removeValue(forKey: context.callable) {
            deferredWrites[context.callable, default: []].formUnion(detached)
        }
    }

    mutating func applyCallbackEffects(of node: SyntaxNode, in context: Context, canSuspend: Bool) {
        guard !unreachableLoopCalls.contains(node.id) else { return }
        let closures = callbacks(in: node)
        let effects = invocationWrites(of: node, closures: closures)
        publishCallbackWrites(effects.writes, definite: effects.definite, after: node, in: context)
        if !effects.detached.isEmpty {
            detachedAtAwait[context.callable, default: []].formUnion(effects.detached)
        }
        if canSuspend, !awaitedCalls.contains(node.id) {
            var replay = ScriptInvocationEffects(flow: self, node: node)
            deferredWrites[context.callable, default: []].formUnion(replay.deferredWrites(from: closures))
        }
    }

    mutating func publishCallbackWrites(
        _ effects: [Mutation], definite: Set<StableID>, after node: SyntaxNode, in context: Context
    ) {
        let call = node.range.utf16Range
        let byLocation = Dictionary(grouping: effects, by: \.location)
        for (location, writes) in byLocation {
            let incoming = binding(location.name, at: call.lowerBound, in: location.scope)
            guard incoming != nil || Self.isIteratorLocation(location) else { continue }
            let initialHint = incoming?.hint ?? ReceiverTypeHint()
            let exact = writes.count == 1 && definite.contains(writes[0].site)
            let hint = if exact {
                writes[0].hint
            } else if writes.allSatisfy({ $0.hint == initialHint }) {
                initialHint
            } else {
                ReceiverTypeHint()
            }
            let effective = assignedHint(hint, to: location)
            let callback = exact ? writes[0].callback
                : writes.reduce(incoming?.scriptCallback ?? .init()) { $0.joined(with: $1.callback) }
            if Self.isIteratorResult(location) {
                // A surrounding expression reads its operands even when their branch ends at the call.
                if writes.allSatisfy({ $0.callback.settlements != nil }), let first = writes.first {
                    iteratorResults[location] = writes.dropFirst()
                        .reduce(first.callback) { $0.joined(with: $1.callback) }
                } else {
                    iteratorResults[location] = callback
                }
                continue
            }
            apply(
                location.name,
                hint: effective,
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
        generatorArguments: [ScriptInvocationEffects.PatternValue]? = nil,
        iterator: ScriptCallbackValue? = nil,
        overriding: [Location: ScriptCallbackValue] = [:]
    ) -> (writes: [Mutation], definite: Set<StableID>, detached: Set<Mutation>) {
        let receiverValue = if hasAsyncIterators, let receiver = Self.iteratorReceiver(in: node) {
            iterator ?? callbackValue(of: receiver, overriding: { overriding[$0] })
        } else {
            ScriptCallbackValue?.none
        }
        let hasIteratorArgument = hasAsyncIterators && Self.invocationArguments(in: node).contains {
            callbackValue(of: $0, overriding: { overriding[$0] }).iterator != nil
        }
        guard !closures.isEmpty || receiverValue?.iterator != nil || hasIteratorArgument else { return ([], [], []) }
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
            generatorArguments: passed == nil ? nil : generatorArguments,
            iterator: receiverValue,
            overriding: overriding
        )
    }

    func isGeneratorTarget(_ callback: ScriptCallbackValue) -> Bool {
        callback.targets.contains { callableNodes[$0].map(ScriptInvocationEffects.isGenerator) == true }
    }

    func joinedPromiseCalls(in expression: SyntaxNode) -> [SyntaxNode] {
        guard let call = Self.resultOperand(in: expression), call.kind == "call_expression",
              let function = call.firstChild(fieldName: "function"), function.kind == "member_expression",
              function.firstChild(fieldName: "property")?.text == "all",
              let promise = function.firstChild(fieldName: "object"), isBuiltinPromise(promise),
              let arguments = call.firstChild(fieldName: "arguments"),
              let array = arguments.children.first(where: ScriptInvocationEffects.isOperand), array.kind == "array"
        else { return [] }
        let operands = array.children.filter(ScriptInvocationEffects.isOperand)
        // One directly adopted result has no sibling operand whose evaluation could observe the wrong order.
        guard operands.count == 1, let child = operands.first,
              let target = Self.resultOperand(in: child), target.kind == "call_expression"
        else { return [] }
        return [target]
    }

    func isPermanentlyPending(_ expression: SyntaxNode) -> Bool {
        guard let value = Self.resultOperand(in: expression), value.kind == "new_expression",
              let constructor = value.firstChild(fieldName: "constructor"), isBuiltinPromise(constructor),
              let executor = Self.invocationArguments(in: value).first.flatMap(Self.callbackOperand),
              let body = executor.firstChild(fieldName: "body"), body.kind == "statement_block"
        else { return false }
        return !body.children.contains(where: ScriptInvocationEffects.isOperand)
    }

    private func isBuiltinPromise(_ node: SyntaxNode) -> Bool {
        node.kind == "identifier" && node.text == "Promise" && !fileNames.contains("Promise")
            && binding("Promise", at: node.range.start.utf16Offset) == nil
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
        let parameters = callbackFormals(in: closure)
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
            if ["identifier", "shorthand_property_identifier"].contains(node.kind), node.text == "arguments" {
                let position = node.range.start.utf16Offset
                if binding(node.text, at: position)?.scriptScope?.lowerBound ?? -1 < body.range.start.utf16Offset {
                    return true
                }
            }
            pending.append(contentsOf: node.children.filter(\.isNamed))
        }
        return false
    }

    /// The positional formals. A TypeScript `this` parameter only annotates the receiver.
    func callbackFormals(in closure: SyntaxNode) -> [SyntaxNode] {
        closure.firstChild(fieldName: "parameters")?.children
            .filter { ScriptInvocationEffects.isOperand($0) && !Self.isThisParameter($0) }
            ?? closure.firstChild(fieldName: "parameter").map { [$0] } ?? []
    }

    func callbackParametersMayEscape(in closure: SyntaxNode) -> Bool {
        if ScriptInvocationEffects.isGenerator(closure) || readsImplicitArguments(in: closure) {
            return true
        }
        guard let body = closure.firstChild(fieldName: "body") else { return true }
        let formals = Set(callbackFormals(in: closure).flatMap {
            Self.names(in: $0.firstChild(fieldName: "pattern") ?? $0)
        })
        var pending = [body]
        while let node = pending.popLast() {
            if Self.callables.contains(node.kind) {
                continue
            }
            let escaping: SyntaxNode? = switch node.kind {
            case "return_statement":
                node.children.first(where: \.isNamed)
            case "assignment_expression" where node.firstChild(fieldName: "left")?.kind != "identifier":
                node.firstChild(fieldName: "right")
            default:
                nil
            }
            if let value = Self.callbackOperand(escaping),
               value.kind == "identifier", formals.contains(value.text)
            {
                return true
            }
            pending.append(contentsOf: node.children.filter(\.isNamed))
        }
        return body.kind == "identifier" && formals.contains(body.text)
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
            let incoming = binding(location.name, at: start, in: location.scope)
            guard incoming != nil || Self.isIteratorLocation(location) else { continue }
            let initial = Value(hint: incoming?.hint ?? .init(), callback: incoming?.scriptCallback ?? .init())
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

    mutating func addBinding(
        _ name: String,
        hint: ReceiverTypeHint,
        evidence: Evidence,
        in range: Range<Int>,
        scope: Range<Int>,
        scriptClassDeclaration: ScriptLocalClassID? = nil,
        scriptCallback: ScriptCallbackValue = .init()
    ) {
        MemberReceiverBindings.addBinding(
            name,
            hint: hint,
            evidence: evidence,
            in: range,
            scriptScope: scope,
            scriptClassDeclaration: scriptClassDeclaration,
            scriptCallback: scriptCallback,
            into: &bindings
        )
        if hasAsyncIterators, !range.isEmpty {
            let location = Location(name: name, scope: scope)
            iteratorSourceRevision = iteratorPreviews.sourceChanged(location, after: iteratorSourceRevision)
        }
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
        let location = Location(name: name, scope: scope)
        if Self.isIteratorProgress(location) {
            iteratorProgressLocations.insert(location)
        }
        if let branch = context.branch {
            writes[branch, default: [:]][location] = Value(hint: hint, callback: callback)
        }
        let end = min(scope.upperBound, context.callable.upperBound, context.branch?.upperBound ?? scope.upperBound)
        addBinding(
            name,
            hint: hint,
            evidence: evidence,
            in: start ..< max(start, end),
            scope: scope,
            scriptCallback: callback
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

    func callbackValue(of value: SyntaxNode?, overriding: (Location) -> ScriptCallbackValue? = { _ in nil })
        -> ScriptCallbackValue
    {
        guard let expression = value, let value = Self.resultOperand(in: expression) else {
            return ScriptCallbackValue()
        }
        if Self.callables.contains(value.kind) {
            return ScriptCallbackValue(targets: [value.id], truth: .truthy)
        }
        switch value.kind {
        case "ternary_expression":
            return ternaryCallbackValue(of: value, overriding: overriding)
        case "binary_expression" where hasAsyncIterators:
            return logicalCallbackValue(of: value, overriding: overriding)
        case "call_expression" where hasAsyncIterators, "await_expression" where hasAsyncIterators:
            return iteratorValue(of: value, overriding: overriding)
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
        case "new_expression" where isPermanentlyPending(value):
            return ScriptCallbackValue(truth: .truthy, settlements: [.never])
        case "true", "array", "object", "new_expression", "class":
            return ScriptCallbackValue(truth: .truthy)
        default:
            return ScriptCallbackValue()
        }
    }

    private func ternaryCallbackValue(
        of value: SyntaxNode, overriding: (Location) -> ScriptCallbackValue?
    ) -> ScriptCallbackValue {
        var pending = [value]
        var result: ScriptCallbackValue?
        while let operand = pending.popLast(), let leaf = Self.resultOperand(in: operand) {
            if leaf.kind == "ternary_expression" {
                pending += [leaf.firstChild(fieldName: "consequence"), leaf.firstChild(fieldName: "alternative")]
                    .compactMap(\.self)
            } else {
                let choice = callbackValue(of: leaf, overriding: overriding)
                result = result?.joined(with: choice) ?? choice
            }
        }
        return result ?? ScriptCallbackValue()
    }

    private func logicalCallbackValue(
        of value: SyntaxNode, overriding: (Location) -> ScriptCallbackValue?
    ) -> ScriptCallbackValue {
        guard let operation = value.firstChild(fieldName: "operator")?.text, ["&&", "||", "??"].contains(operation),
              let left = value.firstChild(fieldName: "left"), let right = value.firstChild(fieldName: "right")
        else { return .init() }
        let prior = callbackValue(of: left, overriding: overriding)
        switch ScriptInvocationEffects.takesRight(operation, when: prior.truth) {
        case true?: return callbackValue(of: right, overriding: overriding)
        case false?: return prior
        default: return prior.joined(with: callbackValue(of: right, overriding: overriding))
        }
    }

    /// A call carries the iterator it returns. An iterator is not thenable, so awaiting one, or a
    /// promise for one, gives that iterator.
    private func iteratorValue(
        of value: SyntaxNode, overriding: (Location) -> ScriptCallbackValue?
    ) -> ScriptCallbackValue {
        if value.kind == "await_expression" {
            let operand = value.children.first(where: ScriptInvocationEffects.isOperand)
            return ScriptCallbackValue(iterator: callbackValue(of: operand, overriding: overriding).iterator)
        }
        let location = iteratorResultLocation(value.id)
        return overriding(location) ?? iteratorResults[location] ?? .init()
    }
}
