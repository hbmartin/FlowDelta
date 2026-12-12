/// Literal operands whose truth, nullishness or thenability is known without evaluation.
extension ScriptIteratorPrefix {
    static func takesRight(of operation: String, left: SyntaxNode?) -> Bool? {
        if operation.hasPrefix("??") {
            return literalNullish(left)
        }
        return literalTruth(left).map { $0 == operation.hasPrefix("&&") }
    }

    static func literalMatch(_ selector: SyntaxNode?, _ candidate: SyntaxNode) -> Bool? {
        guard let left = ScriptReceiverFlow.callbackOperand(selector),
              let right = ScriptReceiverFlow.callbackOperand(candidate)
        else { return nil }
        let literals = ["true", "false", "null", "number", "string"]
        guard literals.contains(left.kind), literals.contains(right.kind) else { return nil }
        if left.kind != right.kind {
            return false
        }
        if left.kind == "number" || left.kind == "string" {
            return left.text == right.text ? true : nil
        }
        return true
    }

    static func literalTruth(_ node: SyntaxNode?) -> Bool? {
        guard let value = ScriptReceiverFlow.callbackOperand(node) else { return nil }
        switch value.kind {
        case "true": return true
        case "false", "null": return false
        case "await_expression": return literalTruth(value.children.first(where: ScriptInvocationEffects.isOperand))
        default: return nil
        }
    }

    static func neverThenable(_ operand: SyntaxNode?) -> Bool {
        guard let operand else { return true }
        return ["number", "string", "template_string", "true", "false", "null", "undefined"]
            .contains(ScriptReceiverFlow.callbackOperand(operand)?.kind ?? "")
    }

    static func literalNullish(_ node: SyntaxNode?) -> Bool? {
        switch ScriptReceiverFlow.callbackOperand(node)?.kind {
        case "null": true
        case "true", "false", "number", "string": false
        default: nil
        }
    }
}
