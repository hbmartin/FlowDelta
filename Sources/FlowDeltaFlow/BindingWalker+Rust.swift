import FlowDeltaCore

extension BindingWalker {
    /// Whether a Rust `loop` has a `break` of its own: one without a label outside any loop nested in it, or one
    /// that names its label. A closure, an async block and a nested item cannot leave the loop around them, and a
    /// macro's tokens are not read.
    static func rustLoopBreaks(_ loop: SyntaxNode) -> Bool {
        guard let body = loop.firstChild(fieldName: "body") else { return false }
        let label = loop.children.first { $0.kind == "label" }?.text
        var pending = [(node: body, nested: false)]
        while let (node, nested) = pending.popLast() {
            if node.kind == "break_expression" {
                let target = node.children.first { $0.kind == "label" }?.text
                if target.map({ $0 == label }) ?? !nested {
                    return true
                }
            }
            guard !ownFlowKinds.contains(node.kind), !node.kind.hasSuffix("_item") else { continue }
            let inner = nested || nestedLoopKinds.contains(node.kind)
            pending.append(contentsOf: node.children.map { ($0, inner) })
        }
        return false
    }

    /// Expressions whose body returns to themselves, as `GenericControlFlowBuilder` lowers them.
    private static let ownFlowKinds: Set<String> = ["closure_expression", "async_block"]
    private static let nestedLoopKinds: Set<String> = ["loop_expression", "while_expression", "for_expression"]
}
