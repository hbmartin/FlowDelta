import FlowDeltaCore

extension CallResolver {
    /// The names a TypeScript, JavaScript or Python body binds. TypeScript and JavaScript contribute
    /// `const`, `let` and `var` names, destructured ones included, and `catch` and `for … of` names. Python contributes
    /// assignment, `for`, `with … as`, `except … as` and `:=` targets. Comprehension loop targets are tracked at
    /// each call site instead. A bare call of one calls the bound value rather
    /// than a function of the same name. Scopes are not told apart, which can only leave a call unresolved. Swift
    /// bindings are `MemberImplicitReads.boundNames`. Go uses scoped `MemberReceiverBindings`.
    ///
    /// The walks keep their own stacks, so that however deeply the body nests they never run out of the thread's.
    static func localBindings(in body: SyntaxNode, language: SourceLanguage) -> Set<String> {
        let family = MemberFamily(language)
        var names: Set<String> = []
        var pending = [body]
        while let node = pending.popLast() {
            if language == .python,
               ["function_definition", "class_definition", "decorated_definition"].contains(node.kind)
            {
                let declaration = PythonEvaluatedExpressions.declaration(in: node)
                if let name = declaration.firstChild(fieldName: "name") {
                    names.insert(name.text)
                }
                for expression in PythonEvaluatedExpressions.beforeBody(of: node) {
                    names.formUnion(PythonComprehension.escapingAssignmentTargets(in: expression))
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
        ],
        .rust: [
            "closure_parameters": ["*"], "for_expression": ["pattern"], "let_condition": ["pattern"],
            "let_declaration": ["pattern"], "parameter": ["pattern"]
        ]
    ]

    /// The names a binding target binds: a name, or the names inside a destructuring pattern, other than its keys,
    /// types and default values.
    private static func collectBindings(in target: SyntaxNode, into names: inout Set<String>) {
        var pending = [target]
        while let node = pending.popLast() {
            if node.kind == "identifier" || node.kind == "shorthand_property_identifier_pattern"
                || node.kind == "shorthand_field_identifier"
            {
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
        "array_pattern", "assignment_pattern", "captured_pattern", "default_parameter", "expression_list",
        "field_pattern", "list_pattern", "list_splat_pattern", "mut_pattern", "object_assignment_pattern",
        "object_pattern", "or_pattern", "pair_pattern", "pattern_list", "ref_pattern", "reference_pattern",
        "rest_pattern", "slice_pattern", "struct_pattern", "tuple_pattern", "tuple_struct_pattern"
    ]
}
