/// Syntax shared by lexical Python binding and receiver analysis.
package enum PythonEvaluatedExpressions {
    package static func declaration(in node: SyntaxNode) -> SyntaxNode {
        node.kind == "decorated_definition" ? node.firstChild(fieldName: "definition") ?? node : node
    }

    /// Defaults and decorators run before the new scope is entered.
    package static func beforeBody(of node: SyntaxNode) -> [SyntaxNode] {
        let definition = declaration(in: node)
        let decorators = node.kind == "decorated_definition" ? node.children.filter { $0.kind == "decorator" } : []
        let defaults = definition.firstChild(fieldName: "parameters")?.children
            .compactMap { $0.firstChild(fieldName: "value") } ?? []
        return decorators + defaults
    }
}

extension PythonReceiverFlow {
    enum State: Hashable {
        case unbound, unknown, variable
        case type(ReceiverTypeHint)
        case classObject(String)
        case localClass(PythonModuleClass)
        case callable(PythonCallableEffects, result: ReceiverTypeHint?)
        case deferred(PythonDeferredCall)
        case imported(MemberReceiverBindings.PythonImportBinding)
    }

    typealias Bindings = [String: State]

    static func matchCaptures(_ node: SyntaxNode) -> [String] {
        matchCaptures(node, kind: { $0.kind }, text: { $0.text }, children: {
            $0.children.filter(\.isNamed).map { ($0, $0.fieldName) }
        })
    }

    static func matchCaptures<Node>(
        _ node: Node, kind: (Node) -> String, text: (Node) -> String, children: (Node) -> [(Node, String?)]
    ) -> [String] {
        let named = children(node)
        let captures: [(Node, String?)]
        switch kind(node) {
        case "dotted_name":
            return named.count == 1 && text(node) != "_" ? [text(node)] : []
        case "case_pattern", "list_pattern", "tuple_pattern", "union_pattern", "as_pattern", "as_pattern_target",
             "splat_pattern":
            captures = named
        case "class_pattern", "keyword_pattern":
            captures = Array(named.dropFirst())
        case "dict_pattern":
            captures = named.filter { kind($0.0) == "splat_pattern" || $0.1 == "value" }
        case "identifier":
            return text(node) == "_" ? [] : [text(node)]
        default:
            return []
        }
        return captures.flatMap { matchCaptures($0.0, kind: kind, text: text, children: children) }
    }

    static func targets(of node: SyntaxNode) -> [String] {
        switch node.kind {
        case "assignment", "augmented_assignment", "for_statement":
            node.firstChild(fieldName: "left").map(pattern) ?? []
        case "named_expression", "as_pattern":
            (node.firstChild(fieldName: "name") ?? node.firstChild(fieldName: "alias")).map(pattern) ?? []
        case "delete_statement":
            node.children.flatMap(pattern)
        default:
            []
        }
    }

    static func pattern(_ node: SyntaxNode) -> [String] {
        if node.kind == "identifier" {
            return [node.text]
        }
        let patterns = [
            "pattern_list",
            "tuple_pattern",
            "list_pattern",
            "list_splat_pattern",
            "tuple",
            "list",
            "expression_list",
            "dictionary_splat_pattern",
            "as_pattern_target"
        ]
        return patterns.contains(node.kind) ? node.children.filter(\.isNamed).flatMap(pattern) : []
    }

    static func imports(in node: SyntaxNode, after state: Bindings = [:]) -> Bindings {
        if node.kind == "import_statement" {
            return packageImports(in: node, after: state)
        }
        var bindings: Bindings = [:]
        for statement in MemberImports.moduleImports(in: node.text, language: .python) {
            for (local, original) in statement.names where local != "*" {
                bindings[local] = .imported(.symbol(module: statement.module, member: original))
            }
        }
        return bindings
    }

    static func packageImports(in node: SyntaxNode, after state: Bindings) -> Bindings {
        var bindings: Bindings = [:]
        for child in node.children where child.fieldName == "name" {
            if let alias = child.firstChild(fieldName: "alias"), let name = child.firstChild(fieldName: "name") {
                bindings[alias.text] = .imported(.namespace(MemberDeclarations.leaves(of: name).map(\.text).joined()))
                continue
            }
            let name = MemberDeclarations.leaves(of: child).map(\.text).joined()
            let parts = name.split(separator: ".")
            guard let root = parts.first.map(String.init) else { continue }
            let prefixes = Set((1 ... parts.count).map { parts.prefix($0).joined(separator: ".") })
            if case let .imported(.package(loaded)) = bindings[root] ?? state[root] {
                bindings[root] = .imported(.package(loaded.union(prefixes)))
            } else {
                bindings[root] = .imported(.package(prefixes))
            }
        }
        return bindings
    }

    static let comprehensions: Set<String> = [
        "list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression"
    ]
}
