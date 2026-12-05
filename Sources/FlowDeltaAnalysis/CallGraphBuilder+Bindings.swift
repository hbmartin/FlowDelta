import FlowDeltaCore

extension CallResolver {
    /// The names a Go, TypeScript, JavaScript or Python body binds anywhere inside it, the parameters of the
    /// functions inside it included: Go `:=`, `var`, `const`, `range` and type-switch names; TypeScript and JavaScript
    /// `const`, `let` and `var` names, destructured ones included, and `catch` and `for … of` names; and Python
    /// assignment, `for`, `with … as`, `except … as` and `:=` targets. Comprehension loop targets are tracked at
    /// each call site instead. A bare call of one calls the bound value rather
    /// than a function of the same name. Scopes are not told apart, which can only leave a call unresolved. Swift
    /// bindings are `MemberImplicitReads.boundNames`.
    ///
    /// The walks keep their own stacks, so that however deeply the body nests they never run out of the thread's.
    static func localBindings(in body: SyntaxNode, language: SourceLanguage) -> Set<String> {
        let family = MemberFamily(language)
        var names: Set<String> = []
        var pending = [body]
        while let node = pending.popLast() {
            if language == .python, node.kind == "function_definition" || node.kind == "class_definition" {
                if let name = node.firstChild(fieldName: "name") {
                    names.insert(name.text)
                }
                continue
            }
            if language == .python, node.kind == "lambda" {
                names.formUnion(PythonComprehension.escapingAssignmentTargets(in: node))
                continue
            }
            if language != .python || node.kind != "for_in_clause" {
                collectBindingTargets(of: node, family: family, into: &names)
            }
            pending.append(contentsOf: node.children)
        }
        return names
    }

    static func collectBindingTargets(of node: SyntaxNode, family: MemberFamily, into names: inout Set<String>) {
        guard let fields = binderFields[family]?[node.kind] else { return }
        for child in node.children where fields.contains(child.fieldName ?? "*") {
            collectBindings(in: child, into: &names)
        }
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
        var pending = [target]
        while let node = pending.popLast() {
            if node.kind == "identifier" || node.kind == "shorthand_property_identifier_pattern" {
                names.insert(node.text)
                continue
            }
            guard patternKinds.contains(node.kind) else { continue }
            pending.append(contentsOf: node.children.filter { child in
                let field = child.fieldName ?? ""
                return field == "value" ? node.kind == "pair_pattern" : !["key", "right", "type"].contains(field)
            })
        }
    }

    private static let patternKinds: Set<String> = [
        "array_pattern", "assignment_pattern", "default_parameter", "expression_list", "list_pattern",
        "list_splat_pattern", "object_assignment_pattern", "object_pattern", "pair_pattern", "pattern_list",
        "rest_pattern", "tuple_pattern"
    ]
}
