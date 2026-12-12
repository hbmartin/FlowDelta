extension PythonReceiverFlow {
    mutating func visitInvocation(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        if node.kind == "await" {
            return visitAwait(node, in: region, state: &state)
        }
        return visitCall(node, in: region, state: &state)
    }

    private mutating func visitAwait(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let operand = node.children.first(where: \.isNamed) else { return true }
        guard visit(operand, in: region, state: &state) else { return false }
        if let writes = deferredCall(of: operand, in: state)?.writes[.coroutine] {
            invalidateGlobals(writes, at: node, in: region, state: &state)
        }
        forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
        return true
    }

    mutating func visitAbruptStatement(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        let value = node.children.first { $0.isNamed && $0.fieldName != "cause" }
        let raised = node.kind == "raise_statement"
        var exception = raised ? builtinException(value) : nil
        for child in node.children where child.isNamed {
            if let type = exception, child.id == value?.id, child.kind == "call" {
                if child.firstChild(fieldName: "arguments") != nil {
                    let arguments = Self.callArguments(child)
                    for argument in arguments {
                        guard visit(argument, in: region, state: &state) else { return false }
                    }
                    exception = Self.constructedException(type, arguments: arguments)
                } else {
                    exception = nil
                }
            } else if !visit(child, in: region, state: &state) {
                return false
            }
        }
        let reraised = value == nil ? handledExceptions.last.flatMap(\.self) : nil
        let kind: ExitKind = raised ? .raising(exception ?? reraised) : .returning
        forward([AbruptExit(kind: kind, delta: [:])], in: region, state: state)
        return false
    }

    private static func constructedException(_ type: String, arguments: [SyntaxNode]) -> String? {
        if arguments.contains(where: { $0.kind == "list_splat" || $0.kind == "dictionary_splat" }) {
            return nil
        }
        if arguments.contains(where: { $0.kind == "keyword_argument" }) {
            return keywordFreeExceptionConstructors.contains(type) ? "TypeError" : nil
        }
        // The multi-argument OSError constructor can return a different concrete exception.
        return type == "OSError" && arguments.count > 1 ? nil : type
    }

    private static let keywordFreeExceptionConstructors: Set<String> = [
        "BaseException", "Exception", "RuntimeError", "NotImplementedError", "TypeError", "ValueError",
        "ArithmeticError", "ZeroDivisionError", "OverflowError", "LookupError", "IndexError", "KeyError",
        "StopIteration", "StopAsyncIteration", "AssertionError", "SystemExit", "KeyboardInterrupt", "GeneratorExit"
    ]

    func builtinException(_ value: SyntaxNode?) -> String? {
        let name = value?.kind == "call" ? value?.firstChild(fieldName: "function") : value
        guard let name, name.kind == "identifier", Self.builtinExceptionParents[name.text] != nil,
              binding(name.text, at: name.range.start.utf16Offset) == nil,
              !namespace.containsBinding(name.text, at: name.range.start.utf16Offset)
        else { return nil }
        return name.text
    }

    static let builtinExceptionParents = [
        "BaseException": "", "Exception": "BaseException",
        "RuntimeError": "Exception", "NotImplementedError": "RuntimeError", "TypeError": "Exception",
        "ValueError": "Exception", "AttributeError": "Exception", "NameError": "Exception",
        "UnboundLocalError": "NameError", "ImportError": "Exception", "ModuleNotFoundError": "ImportError",
        "ArithmeticError": "Exception", "ZeroDivisionError": "ArithmeticError", "OverflowError": "ArithmeticError",
        "LookupError": "Exception", "IndexError": "LookupError", "KeyError": "LookupError",
        "OSError": "Exception", "FileNotFoundError": "OSError", "StopIteration": "Exception",
        "StopAsyncIteration": "Exception", "AssertionError": "Exception", "SystemExit": "BaseException",
        "KeyboardInterrupt": "BaseException", "GeneratorExit": "BaseException"
    ]

    private func callable(_ name: String, at offset: Int, in state: Bindings) -> PythonCallableEffects? {
        if let local = expressionState(name, in: state) {
            if case let .callable(effects, _) = local {
                return effects
            }
            return nil
        }
        return binding(name, at: offset)?.pythonCallableEffects ?? namespace.callable(named: name, at: offset)
    }

    static func joinDeferredCalls(_ states: Set<State>) -> PythonDeferredCall? {
        let calls = states.compactMap { state -> PythonDeferredCall? in
            if case let .deferred(call) = state {
                return call
            }
            return nil
        }
        guard let first = calls.first else { return nil }
        var writes: [PythonExecutionKind: Set<String>] = [:]
        for call in calls {
            for (kind, possible) in call.writes {
                writes[kind, default: []].formUnion(possible)
            }
        }
        let annotations = Set(states.map { state -> ReceiverTypeHint? in
            switch state {
            case let .deferred(call): call.annotation
            case let .type(hint): hint
            default: nil
            }
        })
        let sameResult = calls.count == states.count && calls.allSatisfy {
            $0.result == first.result && Set($0.writes.keys) == Set(first.writes.keys)
        }
        return PythonDeferredCall(
            writes: writes,
            result: sameResult ? first.result : nil,
            annotation: annotations.count == 1 ? annotations.first.flatMap(\.self) : nil,
            comprehensions: calls.reduce(into: []) { $0.formUnion($1.comprehensions) }
        )
    }

    func deferredCall(of node: SyntaxNode, in state: Bindings) -> PythonDeferredCall? {
        if node.kind == "parenthesized_expression", let operand = node.children.first(where: \.isNamed) {
            return deferredCall(of: operand, in: state)
        }
        if node.kind == "assignment", let value = node.firstChild(fieldName: "right") {
            // `a = b = call()` gives every target the same value.
            return deferredCall(of: value, in: state)
        }
        if node.kind == "identifier", case let .deferred(call) = expressionState(node.text, in: state) {
            return call
        }
        return deferredResults[node.id]
    }

    private static func callArguments(_ node: SyntaxNode) -> [SyntaxNode] {
        guard let arguments = node.firstChild(fieldName: "arguments") else { return [] }
        if arguments.kind == "generator_expression" {
            return [arguments]
        }
        let supplied = arguments.children.filter(\.isNamed)
        func isKeyword(_ argument: SyntaxNode) -> Bool {
            argument.kind == "keyword_argument" || argument.kind == "dictionary_splat"
        }
        return supplied.filter { !isKeyword($0) } + supplied.filter(isKeyword)
    }

    private mutating func visitCall(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let function = node.firstChild(fieldName: "function") else { return true }
        deferredResults[node.id] = nil
        guard visit(function, in: region, state: &state) else { return false }
        let offset = function.range.start.utf16Offset
        let named = function.kind == "identifier"
        let effects = named ? callable(function.text, at: offset, in: state) : nil
        let local = named ? expressionState(function.text, in: state) : nil
        let imported = effects == nil && local != .unbound ? importedCallResult(function, at: offset) : nil
        let result = named ? binding(function.text, at: offset)?.pythonCallResult : nil
        let fallback = named && local == nil
            ? namespace.possibleGlobalWrites(of: function.text, at: offset) : [:]
        var writes = effects?.writesByExecutionKind ?? fallback
        let arguments = Self.callArguments(node)
        let builtinIterable = local == nil && effects == nil
            ? builtinIterableArgument(of: function, in: arguments) : nil
        guard let argumentWrites = evaluateArguments(
            arguments, for: effects, builtinIterable: builtinIterable, in: region, state: &state
        ) else { return false }
        if writes.isEmpty {
            invalidateGlobals(argumentWrites, at: node, in: region, state: &state)
        } else {
            if !argumentWrites.isEmpty {
                for kind in writes.keys {
                    writes[kind, default: []].formUnion(argumentWrites)
                }
            }
            if let immediate = writes.removeValue(forKey: .synchronous) {
                invalidateGlobals(immediate, at: node, in: region, state: &state)
            }
        }
        if !writes.isEmpty {
            deferredResults[node.id] = PythonDeferredCall(
                writes: writes, result: effects.flatMap { result ?? $0.annotatedResult }
            )
        } else if let imported {
            deferredResults[node.id] = PythonDeferredCall(writes: [:], result: imported)
        }
        forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
        return true
    }

    static let synchronousIterableBuiltins: Set<String> = [
        "all", "any", "frozenset", "list", "set", "sorted", "sum", "tuple"
    ]

    private func builtinIterableArgument(of function: SyntaxNode, in arguments: [SyntaxNode]) -> StableID? {
        let offset = function.range.start.utf16Offset
        guard function.kind == "identifier", Self.synchronousIterableBuiltins.contains(function.text),
              !isLexicallyOwned(function.text), binding(function.text, at: offset) == nil,
              !namespace.containsBinding(function.text, at: offset),
              let first = arguments.first, !["keyword_argument", "list_splat", "dictionary_splat"].contains(first.kind)
        else { return nil }
        return first.id
    }

    private mutating func evaluateArguments(
        _ arguments: [SyntaxNode],
        for effects: PythonCallableEffects?,
        builtinIterable: StableID?,
        in region: Region,
        state: inout Bindings
    ) -> Set<String>? {
        var argumentWrites: Set<String> = []
        var consumed: [(SyntaxNode, PythonDeferredCall)] = []
        let positional = effects?.parameters
            .filter { $0.kind == .positionalOnly || $0.kind == .positionalOrKeyword } ?? []
        let varargs = effects?.parameters.first { $0.kind == .variadicPositional }
        let kwargs = effects?.parameters.first { $0.kind == .variadicKeyword }
        var index = 0
        var uncertainPosition = false
        for argument in arguments {
            guard visit(argument, in: region, state: &state) else { return nil }
            let label = argument.kind == "keyword_argument" ? argument.firstChild(fieldName: "name")?.text : nil
            let selected: PythonParameter?
            if let label {
                selected = effects?.parameters.first {
                    ($0.kind == .keywordOnly || $0.kind == .positionalOrKeyword) && $0.name == label
                } ?? kwargs
            } else if argument.kind == "list_splat" || argument.kind == "dictionary_splat" {
                selected = nil
                uncertainPosition = uncertainPosition || argument.kind == "list_splat"
            } else {
                selected = uncertainPosition ? nil : positional.indices.contains(index) ? positional[index] : varargs
                index += 1
            }
            if let selected, effects?.usedParameters.contains(selected.name) == false {
                continue
            }
            let value = label == nil ? argument : argument.firstChild(fieldName: "value") ?? argument
            if let callback = callbackWrites(value, in: state) {
                argumentWrites.formUnion(callback)
            } else if let pending = deferredCall(of: value, in: state) {
                if let selected, effects?.iteratorParameters.contains(selected.name) == false,
                   effects?.indirectIteratorParameters.contains(selected.name) != true
                {
                    for (kind, writes) in pending.writes where kind != .generator && kind != .asyncGenerator {
                        argumentWrites.formUnion(writes)
                    }
                } else if argument.id == builtinIterable || iteratesNow(selected, in: effects) {
                    consumed.append((value, pending))
                } else {
                    argumentWrites.formUnion(deferredWrites(
                        pending,
                        at: value,
                        in: region,
                        state: state,
                        escaping: true
                    ))
                }
            }
        }
        for (value, pending) in consumed {
            argumentWrites.formUnion(deferredWrites(pending, at: value, in: region, state: state))
        }
        return argumentWrites
    }

    /// The writes a callable argument can make when the callee calls it, or nil for a value that names none.
    private func callbackWrites(_ value: SyntaxNode, in state: Bindings) -> Set<String>? {
        guard value.kind == "identifier" else { return nil }
        let offset = value.range.start.utf16Offset
        if let callback = callable(value.text, at: offset, in: state) {
            return callback.writes
        }
        guard expressionState(value.text, in: state) == nil, binding(value.text, at: offset) == nil else { return nil }
        // A module name bound only conditionally may still hold a callable.
        let possible = namespace.possibleGlobalWrites(of: value.text, at: offset)
        return possible.isEmpty ? nil : possible.values.reduce(into: []) { $0.formUnion($1) }
    }

    /// Whether the call runs the callee, which iterates this parameter's argument before returning and keeps
    /// no other reference to it.
    private func iteratesNow(_ parameter: PythonParameter?, in effects: PythonCallableEffects?) -> Bool {
        guard let parameter, let effects, effects.kind == .synchronous,
              parameter.kind != .variadicPositional, parameter.kind != .variadicKeyword,
              effects.directIteratorParameters.contains(parameter.name)
        else { return false }
        return effects.iterationBuiltins.allSatisfy { !namespace.containsBinding($0, at: Int.max) }
    }

    private func importedCallResult(_ function: SyntaxNode, at offset: Int) -> ReceiverTypeHint? {
        guard function.kind == "identifier" || function.kind == "attribute",
              let type = MemberReceiverBindings.typeName(MemberDeclarations.leaves(of: function).map(\.text))
        else { return nil }
        let hint = constructedType(type, at: offset)
        guard let imported = hint.pythonImport, !imported.isLocalClass else { return nil }
        return hint
    }

    /// The instance a call of the named class makes, by its lexical or module binding.
    func constructedType(_ type: String, at offset: Int) -> ReceiverTypeHint {
        Self.constructor(type) { binding($0, at: offset) ?? namespace.binding($0, at: offset) }
    }

    /// The callable an assignment such as `effect = swap` or `effect = swap if flag else keep` copies.
    func aliasedCallable(_ node: SyntaxNode, in state: Bindings) -> State? {
        guard node.kind == "assignment", node.firstChild(fieldName: "type") == nil,
              node.firstChild(fieldName: "left")?.kind == "identifier",
              let value = node.firstChild(fieldName: "right")
        else { return nil }
        return callableValue(value, in: state)
    }

    private func callableValue(_ value: SyntaxNode, in state: Bindings) -> State? {
        let operands = value.children.filter { $0.isNamed && $0.kind != "comment" }
        switch value.kind {
        case "identifier":
            break
        case "parenthesized_expression":
            return operands.count == 1 ? callableValue(operands[0], in: state) : nil
        case "conditional_expression":
            // `consequence if condition else alternative`: a name copied from either arm may hold either value.
            guard operands.count == 3 else { return nil }
            let arms = [operands[0], operands[2]].map { callableValue($0, in: state) }
            guard arms.contains(where: { $0 != nil }) else { return nil }
            return Self.joined(Set(arms.map { $0 ?? .unknown }))
        default:
            return nil
        }
        return callableState(named: value.text, at: value.range.start.utf16Offset, in: state)
    }

    /// The callable the name holds at the offset, by its local, lexical or module binding.
    private func callableState(named name: String, at offset: Int, in state: Bindings) -> State? {
        if let local = expressionState(name, in: state) {
            if case .callable = local {
                return local
            }
            return nil
        }
        if let lexical = binding(name, at: offset) {
            return lexical.pythonCallableEffects.map { .callable($0, result: lexical.pythonCallResult) }
        }
        if let effects = namespace.callable(named: name, at: offset) {
            return .callable(effects, result: effects.annotatedResult)
        }
        let possible = namespace.possibleGlobalWrites(of: name, at: offset)
        guard possible.count == 1, let (kind, writes) = possible.first, !writes.isEmpty else { return nil }
        return .callable(PythonCallableEffects(kind: kind, writes: writes), result: nil)
    }

    /// A name that may hold a callable keeps the writes of every callable it may hold, and the shape they share.
    /// A mix of execution kinds runs every write at the call.
    static func joinCallables(_ states: Set<State>) -> State? {
        let callables = states.compactMap { state -> (effects: PythonCallableEffects, result: ReceiverTypeHint?)? in
            if case let .callable(effects, result) = state {
                return (effects, result)
            }
            return nil
        }
        guard let first = callables.first else { return nil }
        let writes = callables.reduce(into: Set<String>()) { $0.formUnion($1.effects.writes) }
        let alike = callables.count == states.count && callables.allSatisfy { callable in
            var effects = callable.effects
            effects.writes = first.effects.writes
            return effects == first.effects
        }
        var effects = first.effects
        effects.writes = writes
        if !alike {
            let kinds = Set(callables.map(\.effects.kind))
            effects = PythonCallableEffects(kind: kinds.count == 1 ? first.effects.kind : .synchronous, writes: writes)
            effects.mayRunWhenCalled = callables.contains { $0.effects.mayRunWhenCalled }
            // A manager's phases replace its execution kind, so every other callable keeps its own kinds beside them.
            if callables.contains(where: { $0.effects.managerWrites != nil }) {
                effects.managerWrites = callables.reduce(into: [:]) { phases, callable in
                    phases.merge(callable.effects.writesByExecutionKind) { $0.union($1) }
                }
            }
        }
        let shared = alike && callables.allSatisfy { $0.result == first.result }
        return .callable(effects, result: shared ? first.result : nil)
    }

    mutating func invalidateGlobals(
        _ writes: Set<String>, at node: SyntaxNode, in region: Region, state: inout Bindings
    ) {
        guard !writes.isEmpty else { return }
        if comprehensionsInProgress.last?.scope == region.scope, let index = comprehensionsInProgress.indices.last {
            comprehensionsInProgress[index].writes.formUnion(writes)
        }
        // A summary only proves that the call may rebind a name, so the name may still hold the callable it held.
        // Any other value becomes unknown.
        let offset = node.range.start.utf16Offset
        let delta = globalWriteDelta(writes, in: region, state: state).keys.map { name in
            (name, callableState(named: name, at: offset, in: state).map { Self.joined([$0, .unknown]) } ?? .unknown)
        }
        apply(Dictionary(uniqueKeysWithValues: delta), from: node.range.end.utf16Offset, in: region, to: &state)
    }

    func globalWriteDelta(_ writes: Set<String>, in region: Region, state: Bindings) -> Bindings {
        let isModule = transfers.scopeBodies[region.scope]?.kind == "module"
        let globals = globalNames.last ?? []
        let eligible = writes.filter { name in
            isModule || globals.contains(name) || expressionState(name, in: state) == nil && !isLexicallyOwned(name)
        }
        return Dictionary(uniqueKeysWithValues: eligible.map { ($0, State.unknown) })
    }

    mutating func consumeIterator(
        _ source: SyntaxNode, kind: PythonExecutionKind, at node: SyntaxNode, in region: Region, state: inout Bindings
    ) {
        if let deferred = deferredCall(of: source, in: state) {
            let writes = deferredWrites(deferred, kind: kind, at: node, in: region, state: state)
            invalidateGlobals(writes, at: node, in: region, state: &state)
        }
        // Advancing any iterator can raise, after the generator body's writes.
        forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
    }

    /// Iterate the iterators this node consumes, and run the pending effects of the values it stores where nothing
    /// tracks them.
    mutating func consumeOrRelease(_ node: SyntaxNode, in region: Region, state: inout Bindings) {
        if node.kind == "list_splat" || node.kind == "yield" && node.children.contains(where: { $0.kind == "from" }),
           let source = node.children.first(where: \.isNamed)
        {
            consumeIterator(source, kind: .generator, at: node, in: region, state: &state)
        }
        var stored: [SyntaxNode] = []
        if Self.displays.contains(node.kind) {
            stored = node.children.filter(\.isNamed)
        } else if node.kind == "assignment", let target = node.firstChild(fieldName: "left"),
                  let value = node.firstChild(fieldName: "right")
        {
            if ["pattern_list", "tuple_pattern", "list_pattern"].contains(target.kind) {
                consumeIterator(value, kind: .generator, at: node, in: region, state: &state)
            } else if ["attribute", "subscript"].contains(target.kind) {
                stored = [value]
            }
        }
        for value in stored {
            if let pending = deferredCall(of: value, in: state) {
                let writes = deferredWrites(pending, at: value, in: region, state: state, escaping: true)
                invalidateGlobals(writes, at: node, in: region, state: &state)
            }
        }
    }

    private static let displays: Set<String> = ["list", "tuple", "set", "dictionary", "pair", "expression_list"]

    /// Freeze an annotation's class before a later local binding can change the meaning of its spelling.
    func annotationState(_ hint: ReceiverTypeHint, at offset: Int) -> State {
        guard let type = hint.type, hint == ReceiverTypeHint(type: type) else { return .type(hint) }
        let eager = namespace.inExecutionOrder(true)
        guard let root = type.split(separator: ".").first.map(String.init),
              let definition = binding(root, at: offset) ?? eager.binding(root, at: offset)
        else { return .type(hint) }
        let resolved = Self.constructor(type) { _ in definition }
        guard let imported = resolved.pythonImport else { return resolved == .init() ? .unknown : .type(hint) }
        return imported.isLocalClass ? .type(resolved) : .deferred(PythonDeferredCall(writes: [:], result: resolved))
    }

    func valueHint(_ node: SyntaxNode?) -> ReceiverTypeHint {
        guard let node else { return ReceiverTypeHint() }
        if node.kind == "identifier" {
            return binding(node.text, at: node.range.start.utf16Offset)?.hint ?? ReceiverTypeHint()
        }
        if node.kind == "parenthesized_expression" {
            return valueHint(node.children.first(where: \.isNamed))
        }
        let awaiting = node.kind == "await"
        var value = awaiting ? node.children.first(where: \.isNamed) : node
        while value?.kind == "parenthesized_expression" {
            value = value?.children.first(where: \.isNamed)
        }
        if awaiting, let value, value.kind == "identifier", let call = binding(
            value.text, at: value.range.start.utf16Offset
        )?.pythonDeferredCall {
            return Self.result(of: call, awaited: true)
        }
        if let value, let call = deferredResults[value.id] {
            return Self.result(of: call, awaited: awaiting)
        }
        if let value, value.kind == "call", let function = value.firstChild(fieldName: "function"),
           let type = MemberReceiverBindings.typeName(MemberDeclarations.leaves(of: function).map(\.text))
        {
            return constructor(type, at: function.range.start.utf16Offset, awaited: awaiting)
        }
        return MemberReceiverBindings.inferredLiteral(node, language: .python) { root in
            binding(root.text, at: root.range.start.utf16Offset) != nil
        }
    }

    private static func result(of call: PythonDeferredCall, awaited: Bool) -> ReceiverTypeHint {
        if !call.exposesResult(awaited: awaited) {
            return ReceiverTypeHint()
        }
        let result = call.result ?? ReceiverTypeHint()
        if awaited, var imported = result.pythonImport {
            imported.awaited = true
            return ReceiverTypeHint(pythonImport: imported)
        }
        return result
    }

    static func annotationHint(_ annotation: SyntaxNode) -> ReceiverTypeHint {
        ReceiverTypeHint.read(MemberDeclarations.leaves(of: annotation).map(\.text), language: .python)
    }
}
