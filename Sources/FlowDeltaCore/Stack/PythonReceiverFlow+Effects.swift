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
            annotation: annotations.count == 1 ? annotations.first.flatMap(\.self) : nil
        )
    }

    func deferredCall(of node: SyntaxNode, in state: Bindings) -> PythonDeferredCall? {
        if node.kind == "parenthesized_expression", let operand = node.children.first(where: \.isNamed) {
            return deferredCall(of: operand, in: state)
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
        var writes = effects.map { [$0.kind: $0.writes] } ?? fallback
        guard let argumentWrites = evaluateArguments(Self.callArguments(node), for: effects, in: region, state: &state)
        else { return false }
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

    private mutating func evaluateArguments(
        _ arguments: [SyntaxNode], for effects: PythonCallableEffects?, in region: Region, state: inout Bindings
    ) -> Set<String>? {
        var argumentWrites: Set<String> = []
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
            if value.kind == "identifier", let callback = callable(
                value.text,
                at: value.range.start.utf16Offset,
                in: state
            ) {
                argumentWrites.formUnion(callback.writes)
            } else if let pending = deferredCall(of: value, in: state) {
                if let selected, effects?.iteratorParameters.contains(selected.name) == false {
                    for (kind, writes) in pending.writes where kind != .generator && kind != .asyncGenerator {
                        argumentWrites.formUnion(writes)
                    }
                } else {
                    argumentWrites.formUnion(pending.allWrites)
                }
            }
        }
        return argumentWrites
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
        if comprehensionsInProgress.last?.scope == region.scope, let index = comprehensionsInProgress.indices.last {
            comprehensionsInProgress[index].writes.formUnion(writes)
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

    mutating func consumeIterator(
        _ source: SyntaxNode, kind: PythonExecutionKind, at node: SyntaxNode, in region: Region, state: inout Bindings
    ) {
        if let writes = deferredCall(of: source, in: state)?.writes[kind] {
            invalidateGlobals(writes, at: node, in: region, state: &state)
        }
    }

    private static func generatorKind(of body: SyntaxNode, clauses: [SyntaxNode], firstIterable: SyntaxNode?)
        -> PythonExecutionKind
    {
        var pending = [body] + clauses
        while let part = pending.popLast() {
            if part.id == firstIterable?.id {
                continue
            }
            if part.kind == "generator_expression" {
                // Its first iterable runs in this scope. Its body and later clauses run on advancement.
                if let iterable = outermostIterable(in: part.children) {
                    pending.append(iterable)
                }
                continue
            }
            if part.kind == "await" || part.kind == "for_in_clause" && part.children.contains(where: {
                $0.kind == "async"
            }) {
                return .asyncGenerator
            }
            let declaration = PythonEvaluatedExpressions.declaration(in: part)
            if ["lambda", "function_definition", "class_definition"].contains(declaration.kind) {
                pending.append(contentsOf: PythonEvaluatedExpressions.beforeBody(of: part))
            } else {
                pending.append(contentsOf: part.children.filter(\.isNamed))
            }
        }
        return .generator
    }

    private static func outermostIterable(in children: [SyntaxNode]) -> SyntaxNode? {
        children.first { $0.kind == "for_in_clause" }?.firstChild(fieldName: "right")
    }

    mutating func visitComprehension(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        deferredResults[node.id] = nil
        guard let body = node.firstChild(fieldName: "body") else { return }
        let clauses = node.children.filter { $0.id != body.id && $0.isNamed }
        let firstIterable = Self.outermostIterable(in: clauses)
        // Even generator creation evaluates its outermost iterable in the enclosing frame.
        if let firstIterable, !visit(firstIterable, in: region, state: &state) {
            return
        }
        let bounds = node.range.utf16Range
        let inner = Region(scope: bounds, through: bounds.upperBound)
        // All targets are local from entry, even before the clause assigning them runs.
        let targets = Set(clauses.filter { $0.kind == "for_in_clause" }
            .compactMap { $0.firstChild(fieldName: "left") }.flatMap(Self.pattern))
        let firstDeferred = firstIterable.flatMap { deferredCall(of: $0, in: state) }
        var values = Dictionary(uniqueKeysWithValues: targets.map { ($0, State.unbound) })
        comprehensionsInProgress.append(Comprehension(scope: inner.scope, enclosing: state))
        for clause in clauses {
            if let target = clause.firstChild(fieldName: "left"), let source = clause.firstChild(fieldName: "right") {
                if source.id != firstIterable?.id {
                    visit(source, in: inner, state: &values)
                }
                let deferred = source.id == firstIterable?.id ? firstDeferred : deferredCall(of: source, in: values)
                if let writes = deferred?.writes[
                    clause.children.contains(where: { $0.kind == "async" }) ? .asyncGenerator : .generator
                ] {
                    invalidateGlobals(writes, at: source, in: inner, state: &values)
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
        let effects = comprehensionsInProgress.removeLast().writes
        if node.kind == "generator_expression" {
            if !effects.isEmpty {
                let kind = Self.generatorKind(of: body, clauses: clauses, firstIterable: firstIterable)
                deferredResults[node.id] = PythonDeferredCall(writes: [kind: effects], result: nil)
            }
            return
        }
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
