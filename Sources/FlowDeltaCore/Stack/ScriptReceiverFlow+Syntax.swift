/// Syntax facts shared by the receiver flow and its replays.
extension ScriptReceiverFlow {
    static func branches(of node: SyntaxNode) -> [SyntaxNode] {
        switch node.kind {
        case "if_statement", "ternary_expression":
            ["consequence", "alternative"].compactMap { node.firstChild(fieldName: $0) }
        case "try_statement":
            ["body", "handler"].compactMap { node.firstChild(fieldName: $0) }
        case "for_statement":
            ["body", "increment"].compactMap { node.firstChild(fieldName: $0) }
        case "do_statement", "for_in_statement", "while_statement":
            node.firstChild(fieldName: "body").map { [$0] } ?? []
        case "switch_body":
            node.children.filter { $0.kind == "switch_case" || $0.kind == "switch_default" }
        case "switch_statement":
            node.firstChild(fieldName: "body").map { [$0] } ?? []
        case "binary_expression" where ["&&", "||", "??"].contains(node.firstChild(fieldName: "operator")?.text ?? ""):
            node.firstChild(fieldName: "right").map { [$0] } ?? []
        case "field_definition", "public_field_definition":
            // An instance field initializer runs only when an instance is constructed, which may never happen.
            node.children.contains { $0.kind == "static" } ? [] : node.firstChild(fieldName: "value").map { [$0] } ?? []
        default:
            []
        }
    }

    /// Whether code can advance an iterator: a call, an await, a `for await` or a `yield` outside nested functions.
    static func mayAdvanceIterators(_ node: SyntaxNode) -> Bool {
        var pending = [node]
        while let next = pending.popLast() {
            if callables.contains(next.kind) {
                continue
            }
            if isInvocation(next) || next.kind == "await_expression" || next.kind == "yield_expression"
                || isForAwait(next)
            {
                return true
            }
            pending.append(contentsOf: next.children.filter(\.isNamed))
        }
        return false
    }

    static func isForAwait(_ node: SyntaxNode) -> Bool {
        node.kind == "for_in_statement" && node.children.contains { $0.kind == "await" }
    }

    static func isEmptyForAwait(_ loop: SyntaxNode) -> Bool {
        guard isForAwait(loop), let array = loop.firstChild(fieldName: "right"), array.kind == "array"
        else { return false }
        return array.children.allSatisfy { !ScriptInvocationEffects.isOperand($0) && $0.kind != "," }
    }

    /// The first suspension in this callable's body, excluding nested callables.
    static func firstSuspension(in body: SyntaxNode) -> SyntaxNode? {
        var pending = [body]
        while let node = pending.popLast() {
            if callables.contains(node.kind) {
                continue
            }
            if node.kind == "await_expression" || isForAwait(node) {
                return node
            }
            pending += node.children.reversed().filter(\.isNamed)
        }
        return nil
    }

    /// The calls whose generators a `yield*` delegates to.
    static func delegatedCalls(of node: SyntaxNode) -> [SyntaxNode] {
        guard node.kind == "yield_expression", node.children.contains(where: { $0.kind == "*" }),
              let operand = node.children.first(where: ScriptInvocationEffects.isOperand)
        else { return [] }
        return ScriptInvocationEffects.possibleResultLeaves(of: operand).filter { $0.kind == "call_expression" }
    }

    static func names(in pattern: SyntaxNode) -> [String] {
        var names: [String] = []
        var pending = [pattern]
        while let node = pending.popLast() {
            switch node.kind {
            case "identifier", "shorthand_property_identifier_pattern":
                names.append(node.text)
            case "pair_pattern":
                if let value = node.firstChild(fieldName: "value") {
                    pending.append(value)
                }
            case "assignment_pattern", "object_assignment_pattern":
                if let lhs = node.firstChild(fieldName: "left") {
                    pending.append(lhs)
                }
            case "array_pattern", "object_pattern", "rest_pattern":
                pending.append(contentsOf: node.children.reversed())
            default:
                break
            }
        }
        return names
    }

    static func isThisParameter(_ parameter: SyntaxNode) -> Bool {
        (parameter.firstChild(fieldName: "pattern") ?? parameter).kind == "this"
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

    static func resultCalls(in expression: SyntaxNode) -> [SyntaxNode] {
        resultNodes(in: expression).filter { $0.kind == "call_expression" }
    }

    static func resultNodes(in expression: SyntaxNode) -> [SyntaxNode] {
        var pending = [expression]
        var results: [SyntaxNode] = []
        while let operand = pending.popLast(), let value = resultOperand(in: operand) {
            switch value.kind {
            case "call_expression":
                results.append(value)
            case "ternary_expression":
                results.append(value)
                pending += [value.firstChild(fieldName: "consequence"), value.firstChild(fieldName: "alternative")]
                    .compactMap(\.self)
            case "binary_expression" where ["&&", "||", "??"].contains(value.firstChild(fieldName: "operator")?.kind):
                results.append(value)
                if let right = value.firstChild(fieldName: "right") {
                    pending.append(right)
                }
            default:
                break
            }
        }
        return results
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
        while ["parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression"]
            .contains(value.kind),
            let operand = value.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
        {
            value = operand
        }
        return value
    }
}
