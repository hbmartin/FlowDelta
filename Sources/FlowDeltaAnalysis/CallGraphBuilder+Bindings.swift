import FlowDeltaCore

extension CallResolver {
    /// The names a Go, TypeScript, JavaScript or Python body binds anywhere inside it, the parameters of the
    /// functions inside it included: Go `:=`, `var`, `const`, `range` and type-switch names; TypeScript and JavaScript
    /// `const`, `let` and `var` names, destructured ones included, and `catch` and `for … of` names; and Python
    /// assignment, `for`, `with … as`, `except … as` and `:=` targets. A bare call of one calls the bound value rather
    /// than a function of the same name. Scopes are not told apart, which can only leave a call unresolved. Swift
    /// bindings are `MemberImplicitReads.boundNames`.
    static func localBindings(in body: SyntaxNode, language: SourceLanguage) -> Set<String> {
        guard let binders = binderFields[MemberFamily(language)] else { return [] }
        var names: Set<String> = []
        func visit(_ node: SyntaxNode) {
            if let fields = binders[node.kind] {
                for child in node.children where fields.contains(child.fieldName ?? "*") {
                    collectBindings(in: child, into: &names)
                }
            }
            for child in node.children {
                visit(child)
            }
        }
        visit(body)
        return names
    }

    /// The fields of each binding node that hold what it binds, by family; `*` for the children that have no field.
    private static let binderFields: [MemberFamily: [String: Set<String>]] = [
        .go: [
            "const_spec": ["name"], "parameter_declaration": ["name"], "range_clause": ["left"],
            "receive_statement": ["left"], "short_var_declaration": ["left"], "type_switch_statement": ["alias"],
            "var_spec": ["name"], "variadic_parameter_declaration": ["name"]
        ],
        .script: [
            "arrow_function": ["parameter"], "catch_clause": ["parameter"], "for_in_statement": ["left"],
            "formal_parameters": ["*"], "optional_parameter": ["pattern"], "required_parameter": ["pattern"],
            "variable_declarator": ["name"]
        ],
        .python: [
            "as_pattern_target": ["*"], "assignment": ["left"], "for_in_clause": ["left"], "for_statement": ["left"],
            "lambda_parameters": ["*"], "named_expression": ["name"]
        ]
    ]

    /// The names a binding target binds: a name, or the names inside a destructuring pattern, other than its keys,
    /// types and default values.
    private static func collectBindings(in target: SyntaxNode, into names: inout Set<String>) {
        if target.kind == "identifier" || target.kind == "shorthand_property_identifier_pattern" {
            names.insert(target.text)
            return
        }
        guard patternKinds.contains(target.kind) else { return }
        for child in target.children {
            let field = child.fieldName ?? ""
            let isTarget = field == "value" ? target.kind == "pair_pattern" : !["key", "right", "type"].contains(field)
            if isTarget {
                collectBindings(in: child, into: &names)
            }
        }
    }

    private static let patternKinds: Set<String> = [
        "array_pattern", "assignment_pattern", "default_parameter", "expression_list", "list_pattern",
        "list_splat_pattern", "object_assignment_pattern", "object_pattern", "pair_pattern", "pattern_list",
        "rest_pattern", "tuple_pattern"
    ]
}
