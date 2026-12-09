extension PythonReceiverFlow {
    mutating func visitAwait(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let operand = node.children.first(where: \.isNamed) else { return true }
        guard visit(operand, in: region, state: &state) else { return false }
        if let pending = deferredCall(of: operand, in: state), pending.effects.kind == .coroutine {
            invalidateGlobals(pending.effects.writes, at: node, in: region, state: &state)
        }
        forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
        return true
    }

    mutating func visitAbruptStatement(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        let value = node.children.first { $0.isNamed && $0.fieldName != "cause" }
        let raised = node.kind == "raise_statement"
        let exception = raised ? builtinException(value) : nil
        for child in node.children where child.isNamed {
            if exception != nil, child.id == value?.id, child.kind == "call" {
                if let arguments = child.firstChild(fieldName: "arguments") {
                    visit(arguments, in: region, state: &state)
                }
            } else {
                visit(child, in: region, state: &state)
            }
        }
        let reraised = value == nil ? handledExceptions.last.flatMap(\.self) : nil
        let kind: ExitKind = raised ? .raising(exception ?? reraised) : .returning
        forward([AbruptExit(kind: kind, delta: [:])], in: region, state: state)
        return false
    }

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
        if let local = state[name] {
            if case let .callable(effects, _) = local {
                return effects
            }
            return nil
        }
        return binding(name, at: offset)?.pythonCallableEffects ?? namespace.callable(named: name, at: offset)
    }

    private func callEffects(of node: SyntaxNode, in state: Bindings) -> PythonCallableEffects? {
        guard node.kind == "call", let function = node.firstChild(fieldName: "function"),
              function.kind == "identifier",
              var effects = callable(function.text, at: function.range.start.utf16Offset, in: state)
        else { return nil }
        effects.writes.formUnion(argumentEffects(of: node, for: effects, in: state))
        return effects
    }

    func deferredCall(of node: SyntaxNode, in state: Bindings) -> PythonDeferredCall? {
        if node.kind == "parenthesized_expression", let operand = node.children.first(where: \.isNamed) {
            return deferredCall(of: operand, in: state)
        }
        if node.kind == "identifier", case let .deferred(call) = state[node.text] {
            return call
        }
        guard let effects = callEffects(of: node, in: state), effects.kind != .synchronous else { return nil }
        let offset = node.firstChild(fieldName: "function")?.range.start.utf16Offset ?? node.range.start.utf16Offset
        let result = node.firstChild(fieldName: "function").flatMap { binding($0.text, at: offset)?.pythonCallResult }
            ?? effects.annotatedResult
        return PythonDeferredCall(effects: effects, result: result)
    }

    private func argumentEffects(
        of node: SyntaxNode, for callee: PythonCallableEffects?, in state: Bindings
    ) -> Set<String> {
        let supplied = node.firstChild(fieldName: "arguments")?.children.filter(\.isNamed) ?? []
        var writes: Set<String> = []
        var index = 0
        for argument in supplied {
            let label = argument.firstChild(fieldName: "name")?.text
            let value = argument.firstChild(fieldName: "value") ?? argument
            let parameter = label ?? callee.flatMap {
                $0.parameters.indices.contains(index) ? $0.parameters[index] : nil
            }
            if label == nil {
                index += 1
            }
            if let parameter, callee?.usedParameters.contains(parameter) == false {
                continue
            }
            if value.kind == "identifier",
               let effects = callable(value.text, at: value.range.start.utf16Offset, in: state)
            {
                writes.formUnion(effects.writes)
            } else if let pending = deferredCall(of: value, in: state) {
                writes.formUnion(pending.effects.writes)
            }
        }
        return writes
    }

    mutating func applyCallEffects(of node: SyntaxNode, in region: Region, state: inout Bindings) {
        if let effects = callEffects(of: node, in: state) {
            if effects.kind == .synchronous {
                invalidateGlobals(effects.writes, at: node, in: region, state: &state)
            }
        } else {
            let possible = argumentEffects(of: node, for: nil, in: state)
            invalidateGlobals(possible, at: node, in: region, state: &state)
        }
    }

    mutating func invalidateGlobals(
        _ writes: Set<String>, at node: SyntaxNode, in region: Region, state: inout Bindings
    ) {
        let globals = globalNames.last ?? []
        let changes = writes.compactMap { name -> (String, State)? in
            globals.contains(name) || state[name] == nil ? (name, .unknown) : nil
        }
        apply(
            Dictionary(uniqueKeysWithValues: changes),
            from: node.range.end.utf16Offset,
            in: region,
            to: &state
        )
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
            return call.effects.kind.exposesResult(awaited: true) ? call.result ?? ReceiverTypeHint()
                : ReceiverTypeHint()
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

    static func annotationHint(_ annotation: SyntaxNode) -> ReceiverTypeHint {
        ReceiverTypeHint.read(MemberDeclarations.leaves(of: annotation).map(\.text), language: .python)
    }
}
