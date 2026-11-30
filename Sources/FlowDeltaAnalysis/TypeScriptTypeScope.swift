import FlowDeltaCore

/// Lexical type parameters that can shadow the names of changed entities.
enum TypeScriptTypeScope {
    static func enclosingParameters(for bodies: Set<StableID>, in root: SyntaxNode) -> [StableID: Set<String>] {
        var byBody: [StableID: Set<String>] = [:]
        func visit(_ node: SyntaxNode, bound: Set<String>) {
            if bodies.contains(node.id) {
                byBody[node.id] = bound
            }
            let declared = parameters(of: node)
            for child in node.children {
                visit(child, bound: parameters(for: child, in: node, inheriting: bound.union(declared)))
            }
        }
        visit(root, bound: [])
        return byBody
    }

    static func parameters(of node: SyntaxNode) -> Set<String> {
        guard let list = node.children.first(where: { $0.kind == "type_parameters" }) else { return [] }
        return Set(list.children.compactMap { $0.firstChild(fieldName: "name")?.text })
    }

    static func parameters(for child: SyntaxNode, in parent: SyntaxNode, inheriting bound: Set<String>) -> Set<String> {
        if parent.kind == "conditional_type", child.fieldName == "consequence",
           let right = parent.firstChild(fieldName: "right")
        {
            return bound.union(inferred(in: right))
        }
        if parent.kind == "mapped_type_clause", child.fieldName == "alias",
           let name = parent.firstChild(fieldName: "name")
        {
            return bound.union([name.text])
        }
        if parent.kind == "index_signature", child.kind != "mapped_type_clause",
           let clause = parent.children.first(where: { $0.kind == "mapped_type_clause" }),
           let name = clause.firstChild(fieldName: "name")
        {
            return bound.union([name.text])
        }
        return bound
    }

    static func isBinding(_ node: SyntaxNode, in parent: SyntaxNode) -> Bool {
        if parent.kind == "infer_type" {
            return parent.children.first(where: \.isNamed)?.id == node.id
        }
        return node.fieldName == "name" && (parent.kind == "type_parameter" || parent.kind == "mapped_type_clause")
    }

    private static func inferred(in node: SyntaxNode) -> [String] {
        switch node.kind {
        case "conditional_type":
            []
        case "infer_type":
            node.children.first(where: \.isNamed).map { [$0.text] } ?? []
        default:
            node.children.flatMap(inferred)
        }
    }
}
