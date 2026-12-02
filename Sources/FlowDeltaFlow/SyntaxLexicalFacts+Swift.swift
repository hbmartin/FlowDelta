import FlowDeltaCore

/// Swift binding rules for ``LexicalWalker``.
extension LexicalWalker {
    private static let swiftConstructKinds: Set<String> = [
        "if_statement", "guard_statement", "while_statement", "repeat_while_statement", "for_statement",
        "switch_statement", "switch_entry", "catch_block"
    ]

    /// Nested type declarations bind their name; their bodies run later.
    private static let swiftDeclarationKinds: Set<String> = ["class_declaration", "protocol_declaration"]

    /// Syntax that names something other than a variable: an argument label, a member after a dot, a key path.
    private static let swiftNameKinds: Set<String> = [
        "value_argument_label", "navigation_suffix", "key_path_expression", "key_path_string_expression",
        "comment", "multiline_comment", "defer_statement"
    ]

    mutating func walkSwift(_ node: SyntaxNode) {
        let kind = node.kind
        if kind == "simple_identifier" {
            use(node.text)
        } else if Self.swiftNameKinds.contains(kind) || Self.isTypeSyntax(node) {
            return
        } else if Self.swiftConstructKinds.contains(kind) {
            walkConstruct(node)
        } else if kind == "function_declaration" {
            walkSwiftNestedFunction(node)
        } else if Self.swiftDeclarationKinds.contains(kind) {
            // A local type cannot capture the function's locals, so it only binds its name.
            if let name = node.firstChild(fieldName: "name"), !Self.isTypeSyntax(name) {
                define(name.text, declaring: true)
            }
        } else {
            walkSwiftExpression(node)
        }
    }

    private mutating func walkSwiftExpression(_ node: SyntaxNode) {
        switch node.kind {
        case "property_declaration":
            walkSwiftProperty(node)
        case "assignment":
            walkSwiftAssignment(node)
        case "prefix_expression":
            walkSwiftPrefix(node)
        case "lambda_literal":
            walkSwiftClosure(node)
        case "tuple_expression":
            // A tuple's labels name its elements.
            for child in node.children where child.fieldName != "name" {
                walkSwift(child)
            }
        case "control_transfer_statement":
            // `break label` and `continue label` name a statement.
            if let keyword = node.children.first, keyword.text == "break" || keyword.text == "continue" {
                return
            }
            node.children.forEach { walkSwift($0) }
        default:
            node.children.forEach { walkSwift($0) }
        }
    }

    // MARK: Headers

    mutating func walkSwiftHeader(of construct: SyntaxNode, roots: [SyntaxNode]) {
        switch construct.kind {
        case "for_statement":
            walkSwiftLoopHeader(roots)
        case "switch_entry":
            for root in roots {
                if root.kind == "switch_pattern" {
                    bindSwiftPattern(root.children, binding: false)
                } else if root.isNamed, root.kind != "where_keyword", root.kind != "default_keyword" {
                    walkSwift(root)
                }
            }
        case "catch_block":
            walkSwiftCatchHeader(roots)
        case "switch_statement":
            roots.forEach { walkSwift($0) }
        default:
            walkSwiftConditions(roots)
        }
    }

    /// The sequence is evaluated once; then each element binds the pattern and is filtered by `where`.
    private mutating func walkSwiftLoopHeader(_ roots: [SyntaxNode]) {
        for root in roots where root.fieldName != "item" && root.kind != "where_clause" {
            walkSwift(root)
        }
        for pattern in roots where pattern.fieldName == "item" {
            let isCase = pattern.children.first.map { !$0.isNamed && $0.kind == "case" } ?? false
            bindSwiftPattern(isCase ? pattern.children : [pattern], binding: !isCase)
        }
        roots.filter { $0.kind == "where_clause" }.forEach { walkSwift($0) }
    }

    private mutating func walkSwiftCatchHeader(_ roots: [SyntaxNode]) {
        if !roots.contains(where: { $0.fieldName == "error" }) {
            // A bare `catch` binds `error`.
            define("error", declaring: true)
        }
        for root in roots where root.kind != "catch_keyword" {
            if root.fieldName == "error" {
                bindSwiftPattern([root], binding: false)
            } else {
                walkSwift(root)
            }
        }
    }

    /// Walks the comma-separated conditions of an `if`, `guard`, `while` or `repeat`, where `let x = value`,
    /// `let x` and `case pattern = value` bind names for the conditions after them.
    private mutating func walkSwiftConditions(_ roots: [SyntaxNode]) {
        var clauses: [[SyntaxNode]] = [[]]
        for root in roots {
            if !root.isNamed, root.kind == "," {
                clauses.append([])
            } else {
                clauses[clauses.count - 1].append(root)
            }
        }
        for clause in clauses {
            let binds = clause.contains { node in
                node.kind == "value_binding_pattern" || node.fieldName == "bound_identifier"
                    || (!node.isNamed && node.kind == "case")
            }
            guard binds else {
                clause.forEach { walkSwift($0) }
                continue
            }
            let equals = clause.firstIndex { !$0.isNamed && $0.kind == "=" }
            let pattern = equals.map { Array(clause[..<$0]) } ?? clause
            if let equals {
                clause[(equals + 1)...].forEach { walkSwift($0) }
            } else {
                // `if let value` reads the optional `value` it unwraps.
                for name in pattern where name.fieldName == "bound_identifier" {
                    use(name.text)
                }
            }
            bindSwiftPattern(pattern, binding: false)
        }
    }

    /// Binds a pattern's names. A `let` or `var` makes the names after it bindings; elsewhere a name is a value the
    /// pattern compares against, and a name after a dot is an enum case.
    private mutating func bindSwiftPattern(_ nodes: [SyntaxNode], binding initial: Bool) {
        var binding = initial
        var afterDot = false
        for node in nodes {
            defer { afterDot = !node.isNamed && node.kind == "." }
            if Self.isTypeSyntax(node) || Self.swiftNameKinds.contains(node.kind) {
                continue
            }
            switch node.kind {
            case "value_binding_pattern":
                binding = true
            case "case" where !node.isNamed:
                binding = false
            case "simple_identifier":
                if afterDot {
                    continue
                }
                if binding || node.fieldName == "bound_identifier" {
                    define(node.text, declaring: true)
                } else {
                    use(node.text)
                }
            case "pattern", "switch_pattern", "tuple_pattern", "type_casting_pattern":
                bindSwiftPattern(node.children, binding: binding)
            default:
                if binding {
                    bindSwiftPattern(node.children, binding: true)
                } else {
                    walkSwift(node)
                }
            }
        }
    }

    // MARK: Statements and expressions

    /// `let a = x, b = y` evaluates each value before binding its pattern; `var x: Int` declares `x` without a value,
    /// so it is a local that later assignments define.
    private mutating func walkSwiftProperty(_ node: SyntaxNode) {
        var pattern: SyntaxNode?
        for child in node.children {
            if child.fieldName == "name", child.kind == "pattern" {
                pattern.map { declareSwiftPattern($0) }
                pattern = child
            } else if child.fieldName == "value" {
                walkSwift(child)
                if let bound = pattern {
                    bindSwiftPattern([bound], binding: true)
                }
                pattern = nil
            }
        }
        pattern.map { declareSwiftPattern($0) }
    }

    /// Declares the names a pattern without a value binds.
    private mutating func declareSwiftPattern(_ pattern: SyntaxNode) {
        var pending = [pattern]
        while let node = pending.popLast() {
            if Self.isTypeSyntax(node) {
                continue
            }
            if node.kind == "simple_identifier" {
                declare(node.text)
            } else {
                pending.append(contentsOf: node.children.reversed())
            }
        }
    }

    private mutating func walkSwiftAssignment(_ node: SyntaxNode) {
        node.children.filter { $0.fieldName == "result" }.forEach { walkSwift($0) }
        let operatorText = node.firstChild(fieldName: "operator")?.text ?? "="
        for target in node.children where target.fieldName == "target" {
            bindSwiftTarget(target, compound: operatorText != "=")
        }
    }

    /// An identifier target is written (and read first by `+=`); a member or subscript target reads its operands.
    private mutating func bindSwiftTarget(_ target: SyntaxNode, compound: Bool) {
        switch target.kind {
        case "simple_identifier":
            if compound {
                use(target.text)
            }
            define(target.text)
        case "directly_assignable_expression", "tuple_expression":
            for child in target.children where child.isNamed && child.fieldName != "name" {
                bindSwiftTarget(child, compound: compound)
            }
        default:
            walkSwift(target)
        }
    }

    private mutating func walkSwiftPrefix(_ node: SyntaxNode) {
        let operation = node.firstChild(fieldName: "operation")?.text
        guard operation != "." else {
            // `.member` names a member of the contextual type.
            return
        }
        for target in node.children where target.fieldName == "target" {
            walkSwift(target)
            if operation == "&", target.kind == "simple_identifier" {
                // An `inout` argument may be written.
                possiblyDefine(target.text)
            }
        }
    }

    /// A nested function binds its name and, like a closure, reads what its body captures and may assign it.
    private mutating func walkSwiftNestedFunction(_ node: SyntaxNode) {
        let name = node.firstChild(fieldName: "name").flatMap { $0.kind == "simple_identifier" ? $0.text : nil }
        if let name {
            define(name, declaring: true)
        }
        var inner = LexicalWalker(language: language)
        if let name {
            inner.define(name, declaring: true)
        }
        for parameter in node.children where parameter.kind == "parameter" {
            for child in parameter.children where child.fieldName == "name" && child.kind == "simple_identifier" {
                inner.define(child.text, declaring: true)
            }
        }
        for child in node.children where child.fieldName == "default_value" || child.fieldName == "body" {
            inner.walkSwift(child)
        }
        capture(inner)
    }

    private mutating func walkSwiftClosure(_ node: SyntaxNode) {
        var inner = LexicalWalker(language: language)
        for child in node.children {
            if child.kind == "lambda_function_type" {
                for parameter in child.descendants where parameter.kind == "lambda_parameter" {
                    for name in parameter.children where name.fieldName == "name" {
                        inner.define(name.text, declaring: true)
                    }
                }
            } else if child.kind == "capture_list" {
                walkSwift(child)
            } else {
                inner.walkSwift(child)
            }
        }
        capture(inner)
    }
}
