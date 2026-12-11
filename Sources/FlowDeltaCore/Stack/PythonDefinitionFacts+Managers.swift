import SwiftTreeSitter

extension PythonPackageBindings {
    /// Recognize a single unconditional yield, including one protected by a cleanup-only try.
    func managerSegments(in statements: [Node]) -> (entry: [Node], exit: [Node])? {
        var entry: [Node] = []
        var exit: [Node]?
        for statement in statements {
            if statement.nodeType == "expression_statement", children(statement).first?.nodeType == "yield" {
                guard exit == nil else { return nil }
                entry.append(statement)
                exit = []
            } else if statement.nodeType == "try_statement",
                      let body = statement.child(byFieldName: "body"),
                      let finalizer = children(statement).first(where: { $0.nodeType == "finally_clause" }),
                      children(statement).allSatisfy({ $0 == body || $0 == finalizer || $0.nodeType == "comment" }),
                      let inner = managerSegments(in: children(body))
            {
                guard exit == nil else { return nil }
                entry += inner.entry
                exit = inner.exit + [finalizer]
            } else {
                let declaration = statement.child(byFieldName: "definition") ?? statement
                guard Self.definitionScopes.contains(declaration.nodeType ?? "")
                    || ["expression_statement", "global_statement", "pass_statement", "comment"]
                    .contains(statement.nodeType ?? "")
                else { return nil }
                if exit != nil {
                    exit?.append(statement)
                } else {
                    entry.append(statement)
                }
            }
        }
        return exit.map { (entry, $0) }
    }

    func managerWrites(in statements: [Node], globals: Set<String>, text: String) -> Set<String> {
        var pending = statements
        var written: Set<String> = []
        while let node = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            if Self.definitionScopes.contains(declaration.nodeType ?? "") {
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    written.insert(name)
                }
                pending += definitionInputs(of: node, declaration: declaration)
                continue
            }
            written.formUnion(targets(in: node).flatMap { names(in: $0, text: text) })
            pending += children(node)
        }
        return written.intersection(globals)
    }
}
