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
        if let effects = deferredCall(of: operand, in: state)?.effects, effects.kind == .coroutine {
            invalidateGlobals(effects.writes, at: node, in: region, state: &state)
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
                if let arguments = child.firstChild(fieldName: "arguments") {
                    guard visit(arguments, in: region, state: &state) else { return false }
                    exception = Self.constructedException(type, arguments: arguments.children.filter(\.isNamed))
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
        if let local = state[name] {
            if case let .callable(effects, _) = local {
                return effects
            }
            return nil
        }
        return binding(name, at: offset)?.pythonCallableEffects ?? namespace.callable(named: name, at: offset)
    }

    func deferredCall(of node: SyntaxNode, in state: Bindings) -> PythonDeferredCall? {
        if node.kind == "parenthesized_expression", let operand = node.children.first(where: \.isNamed) {
            return deferredCall(of: operand, in: state)
        }
        if node.kind == "identifier", case let .deferred(call) = state[node.text] {
            return call
        }
        return deferredResults[node.id]
    }

    private mutating func visitCall(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let function = node.firstChild(fieldName: "function") else { return true }
        deferredResults[node.id] = nil
        guard visit(function, in: region, state: &state) else { return false }
        let offset = function.range.start.utf16Offset
        let named = function.kind == "identifier"
        let effects = named ? callable(function.text, at: offset, in: state) : nil
        let imported = effects == nil ? importedCallResult(function, at: offset) : nil
        let result = named ? binding(function.text, at: offset)?.pythonCallResult : nil
        let fallback = named && state[function.text] == nil
            ? namespace.possibleGlobalWrites(of: function.text, at: offset) : []
        var writes = effects?.writes ?? fallback
        let supplied = node.firstChild(fieldName: "arguments")?.children.filter(\.isNamed) ?? []
        let positional = effects?.parameters
            .filter { $0.kind == .positionalOnly || $0.kind == .positionalOrKeyword } ?? []
        let varargs = effects?.parameters.first { $0.kind == .variadicPositional }
        let kwargs = effects?.parameters.first { $0.kind == .variadicKeyword }
        var index = 0
        var uncertainPosition = false
        for argument in supplied {
            guard visit(argument, in: region, state: &state) else { return false }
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
            if value.kind == "identifier", let callback = callable(
                value.text,
                at: value.range.start.utf16Offset,
                in: state
            ) {
                writes.formUnion(callback.writes)
            } else if let pending = deferredCall(of: value, in: state)?.effects {
                writes.formUnion(pending.writes)
            }
        }
        if var selected = effects, selected.kind != .synchronous {
            selected.writes = writes
            deferredResults[node.id] = PythonDeferredCall(
                effects: selected, result: result ?? selected.annotatedResult
            )
        } else {
            invalidateGlobals(writes, at: node, in: region, state: &state)
            if let imported {
                deferredResults[node.id] = PythonDeferredCall(effects: nil, result: imported)
            }
        }
        forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
        return true
    }

    private func importedCallResult(_ function: SyntaxNode, at offset: Int) -> ReceiverTypeHint? {
        guard function.kind == "identifier" || function.kind == "attribute",
              let type = MemberReceiverBindings.typeName(MemberDeclarations.leaves(of: function).map(\.text))
        else { return nil }
        let hint = Self.constructor(type) { binding($0, at: offset) ?? namespace.binding($0, at: offset) }
        guard let imported = hint.pythonImport, !imported.isLocalClass else { return nil }
        return hint
    }

    mutating func invalidateGlobals(
        _ writes: Set<String>, at node: SyntaxNode, in region: Region, state: inout Bindings
    ) {
        guard !writes.isEmpty else { return }
        if comprehensionWrites.last?.scope == region.scope, let index = comprehensionWrites.indices.last {
            comprehensionWrites[index].writes.formUnion(writes)
        }
        let globals = globalNames.last ?? []
        let changes = writes.compactMap { name -> (String, State)? in
            if globals.contains(name) || state[name] == nil && !isLexicallyOwned(name) {
                return (name, .unknown)
            }
            return nil
        }
        apply(
            Dictionary(uniqueKeysWithValues: changes),
            from: node.range.end.utf16Offset,
            in: region,
            to: &state
        )
    }

    mutating func visitComprehension(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let bounds = node.range.utf16Range
        let inner = Region(scope: bounds, through: bounds.upperBound)
        var values: [String: State] = [:]
        var firstIterable = true
        comprehensionWrites.append((inner.scope, []))
        for clause in node.children where clause.id != body.id && clause.isNamed {
            if let target = clause.firstChild(fieldName: "left"), let source = clause.firstChild(fieldName: "right") {
                if firstIterable {
                    // Even generator creation evaluates its outermost iterable.
                    visit(source, in: region, state: &state)
                    firstIterable = false
                } else {
                    visit(source, in: inner, state: &values)
                }
                let element = target.kind == "identifier" ? valueHint(source).iteration?.first.flatMap(\.self) : nil
                let updates = Dictionary(uniqueKeysWithValues: Set(Self.pattern(target)).map { name in
                    (
                        name,
                        element.map { State.type(ReceiverTypeHint(type: $0)) }
                            ?? (binding(name, at: source.range.start.utf16Offset) == nil ? .variable : .unknown)
                    )
                })
                apply(updates, from: source.range.end.utf16Offset, in: inner, to: &values)
                record(updates, from: body.range.start.utf16Offset, in: inner.ending(at: body.range.end.utf16Offset))
            } else {
                visit(clause, in: inner, state: &values)
            }
        }
        visit(body, in: inner.ending(at: body.range.end.utf16Offset), state: &values)
        let effects = comprehensionWrites.removeLast().writes
        guard node.kind != "generator_expression" else { return }
        invalidateGlobals(effects, at: node, in: region, state: &state)
        let writes = Self.lexicalNames(in: node).writes
        apply(
            Dictionary(uniqueKeysWithValues: writes.map { ($0, State.unknown) }),
            from: bounds.upperBound,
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
        if let effects = call.effects, !effects.kind.exposesResult(awaited: awaited) {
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
