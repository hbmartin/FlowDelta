import FlowDeltaCore

/// TypeScript and JavaScript binding rules for ``LexicalWalker``.
extension LexicalWalker {
    private static let scriptConstructKinds: Set<String> = [
        "if_statement", "while_statement", "do_statement", "for_statement", "for_in_statement", "switch_statement",
        "switch_case", "switch_default", "catch_clause"
    ]

    private static let scriptClosureKinds: Set<String> = [
        "arrow_function", "function_expression", "function", "generator_function", "method_definition"
    ]

    /// Nested function declarations bind their name and, like closures, read what their bodies capture.
    private static let scriptFunctionDeclarationKinds: Set<String> = [
        "function_declaration", "generator_function_declaration"
    ]

    /// A class declaration or expression (the named `class` node; the anonymous one is its keyword).
    private static let scriptClassKinds: Set<String> = ["class", "class_declaration", "abstract_class_declaration"]

    /// Syntax that holds no variable: member and property names, labels, literals, keywords and types, and signatures
    /// without a body (overloads, abstract methods, index signatures), whose parameters name nothing that runs.
    private static let scriptNameKinds: Set<String> = [
        "property_identifier", "private_property_identifier", "statement_identifier", "comment", "string", "number",
        "regex", "this", "super", "class", "enum_declaration", "break_statement", "continue_statement",
        "function_signature", "method_signature", "abstract_method_signature", "index_signature", "call_signature",
        "construct_signature", "property_signature"
    ]

    /// Operators whose right side runs only sometimes, so its writes may not happen.
    private static let shortCircuitOperators: Set<String> = ["&&", "||", "??", "&&=", "||=", "??="]

    mutating func walkScript(_ node: SyntaxNode) {
        let kind = node.kind
        if kind == "identifier" || kind == "shorthand_property_identifier" {
            use(node.text)
        } else if node.isNamed, Self.scriptClassKinds.contains(kind) {
            walkScriptClass(node)
        } else if Self.scriptNameKinds.contains(kind) || Self.isTypeSyntax(node) {
            return
        } else if Self.scriptConstructKinds.contains(kind) {
            walkConstruct(node)
        } else if Self.scriptClosureKinds.contains(kind) || Self.scriptFunctionDeclarationKinds.contains(kind) {
            if Self.scriptFunctionDeclarationKinds.contains(kind), let name = node.firstChild(fieldName: "name") {
                define(name.text, declaring: true)
            }
            walkScriptClosure(node)
        } else if kind == "statement_block" || kind == "switch_body" {
            let bindings = scriptBlockBindings(node.children)
            withScriptBindings(bindings) { walker in
                node.children.forEach { walker.walkScript($0) }
            }
        } else {
            walkScriptExpression(node)
        }
    }

    private mutating func walkScriptExpression(_ node: SyntaxNode) {
        let operatorText = node.firstChild(fieldName: "operator")?.text ?? ""
        switch node.kind {
        case "member_expression":
            node.children.filter { $0.fieldName == "object" }.forEach { walkScript($0) }
        case "pair":
            for child in node.children where child.fieldName != "key" || child.kind == "computed_property_name" {
                walkScript(child)
            }
        case "variable_declarator":
            node.children.filter { $0.fieldName == "value" }.forEach { walkScript($0) }
            node.children.filter { $0.fieldName == "name" }.forEach { bindScript($0, declaring: true) }
        case "assignment_expression":
            node.children.filter { $0.fieldName == "right" }.forEach { walkScript($0) }
            node.children.filter { $0.fieldName == "left" }.forEach { bindScript($0, declaring: false) }
        case "augmented_assignment_expression" where Self.shortCircuitOperators.contains(operatorText):
            // `x ??= y` reads `x`, then only sometimes evaluates `y` and assigns `x`.
            let left = node.children.filter { $0.fieldName == "left" }
            let right = node.children.filter { $0.fieldName == "right" }
            left.forEach { walkScript($0) }
            walkAlternatives([{ walker in
                right.forEach { walker.walkScript($0) }
                left.forEach { walker.writeScriptTarget($0) }
            }], exhaustive: false)
        case "augmented_assignment_expression":
            let left = node.children.filter { $0.fieldName == "left" }
            left.forEach { walkScript($0) }
            node.children.filter { $0.fieldName == "right" }.forEach { walkScript($0) }
            left.forEach { writeScriptTarget($0) }
        case "binary_expression" where Self.shortCircuitOperators.contains(operatorText):
            node.children.filter { $0.fieldName == "left" }.forEach { walkScript($0) }
            let right = node.children.filter { $0.fieldName == "right" }
            walkAlternatives([{ walker in right.forEach { walker.walkScript($0) } }], exhaustive: false)
        case "ternary_expression":
            node.children.filter { $0.fieldName == "condition" }.forEach { walkScript($0) }
            let arms = ["consequence", "alternative"].map { field in
                let arm = node.children.filter { $0.fieldName == field }
                return { (walker: inout LexicalWalker) in arm.forEach { walker.walkScript($0) } }
            }
            walkAlternatives(arms, exhaustive: true)
        case "update_expression":
            for argument in node.children where argument.fieldName == "argument" {
                walkScript(argument)
                writeScriptTarget(argument)
            }
        default:
            node.children.forEach { walkScript($0) }
        }
    }

    /// Access to the target's operands has already been recorded.
    private mutating func writeScriptTarget(_ target: SyntaxNode) {
        if target.kind == "identifier" {
            define(target.text)
        }
    }

    private func scriptBlockBindings(_ statements: [SyntaxNode]) -> Set<String> {
        var bindings = LexicalWalker(language: language)
        for statement in statements {
            switch statement.kind {
            case "lexical_declaration":
                for declarator in statement.children where declarator.kind == "variable_declarator" {
                    if let name = declarator.firstChild(fieldName: "name") {
                        bindings.bindScript(name, declaring: true)
                    }
                }
            case "function_declaration", "generator_function_declaration", "class_declaration":
                if let name = statement.firstChild(fieldName: "name") {
                    bindings.define(name.text, declaring: true)
                }
            default:
                continue
            }
        }
        return bindings.declarations
    }

    // MARK: Headers

    /// Nested constructs share one flow node, so merge their alternatives here instead of in the CFG.
    mutating func walkNestedScriptConstruct(_ node: SyntaxNode) -> Bool {
        switch node.kind {
        case "if_statement":
            if let condition = node.firstChild(fieldName: "condition") {
                walkScript(condition)
            }
            let arms = ["consequence", "alternative"].compactMap { node.firstChild(fieldName: $0) }
            walkScriptArms(arms, exhaustive: arms.count == 2)
        case "while_statement", "do_statement":
            walkScriptConditionalLoop(node)
        case "for_statement":
            walkScriptFor(node)
        case "for_in_statement":
            walkScriptForIn(node)
        case "switch_statement":
            walkScriptSwitch(node)
        case "catch_clause":
            walkScriptCatch(node)
        default:
            return false
        }
        return true
    }

    private mutating func walkScriptConditionalLoop(_ node: SyntaxNode) {
        let body = node.firstChild(fieldName: "body")
        let condition = node.firstChild(fieldName: "condition")
        if node.kind == "do_statement" {
            if let body {
                walkScript(body)
            }
            if let condition {
                walkScript(condition)
            }
        } else {
            if let condition {
                walkScript(condition)
            }
            if let body {
                walkScriptArms([body], exhaustive: false)
            }
        }
    }

    private mutating func walkScriptFor(_ node: SyntaxNode) {
        let initializer = node.children.filter { $0.fieldName == "initializer" }
        withScriptBindings(scriptBlockBindings(initializer)) { walker in
            initializer.forEach { walker.walkScript($0) }
            if let condition = node.firstChild(fieldName: "condition") {
                walker.walkScript(condition)
            }
            let iteration = ["body", "increment"].compactMap { node.firstChild(fieldName: $0) }
            walker.walkAlternatives([{ branch in iteration.forEach { branch.walkScript($0) } }], exhaustive: false)
        }
    }

    private mutating func walkScriptForIn(_ node: SyntaxNode) {
        if let iterable = node.firstChild(fieldName: "right") {
            walkScript(iterable)
        }
        let target = node.firstChild(fieldName: "left")
        let kind = node.firstChild(fieldName: "kind")?.text
        var bindings = LexicalWalker(language: language)
        if let target, kind == "let" || kind == "const" {
            bindings.bindScript(target, declaring: true)
        }
        withScriptBindings(bindings.declarations) { walker in
            walker.walkAlternatives([{ branch in
                if let target {
                    branch.bindScript(target, declaring: kind != nil)
                }
                if let body = node.firstChild(fieldName: "body") {
                    branch.walkScript(body)
                }
            }], exhaustive: false)
        }
    }

    private mutating func walkScriptSwitch(_ node: SyntaxNode) {
        if let value = node.firstChild(fieldName: "value") {
            walkScript(value)
        }
        let arms = node.firstChild(fieldName: "body")?.children.filter {
            $0.kind == "switch_case" || $0.kind == "switch_default"
        } ?? []
        let bindings = scriptBlockBindings(arms.flatMap(\.children))
        withScriptBindings(bindings) { $0.walkScriptArms(arms, exhaustive: false) }
    }

    private mutating func walkScriptCatch(_ node: SyntaxNode) {
        var bindings = LexicalWalker(language: language)
        if let parameter = node.firstChild(fieldName: "parameter") {
            bindings.bindScript(parameter, declaring: true)
        }
        withScriptBindings(bindings.declarations) { walker in
            if let body = node.firstChild(fieldName: "body") {
                walker.walkScript(body)
            }
        }
    }

    private mutating func walkScriptArms(_ arms: [SyntaxNode], exhaustive: Bool) {
        walkAlternatives(arms.map { arm in { $0.walkScript(arm) } }, exhaustive: exhaustive)
    }

    mutating func walkScriptHeader(of construct: SyntaxNode, roots: [SyntaxNode]) {
        switch construct.kind {
        case "for_in_statement":
            // `for (const x of xs)` evaluates `xs`, then binds `x` for each element.
            roots.filter { $0.fieldName == "right" }.forEach { walkScript($0) }
            let declares = construct.firstChild(fieldName: "kind") != nil
            roots.filter { $0.fieldName == "left" }.forEach { bindScript($0, declaring: declares) }
        case "catch_clause":
            roots.filter { $0.fieldName == "parameter" }.forEach { bindScript($0, declaring: true) }
        case "switch_case":
            roots.filter { $0.fieldName == "value" }.forEach { walkScript($0) }
        case "switch_default":
            return
        default:
            // A C-style `for` header runs its initializer, condition and update in source order.
            roots.forEach { walkScript($0) }
        }
    }

    // MARK: Bindings

    /// Binds the names a declaration, parameter or assignment target names; member and subscript targets only read
    /// their operands, and default values are read before their name is bound.
    private mutating func bindScript(_ target: SyntaxNode, declaring: Bool) {
        switch target.kind {
        case "identifier", "shorthand_property_identifier_pattern":
            define(target.text, declaring: declaring)
        case "object_pattern", "array_pattern", "rest_pattern", "parenthesized_expression":
            for child in target.children where child.isNamed && !Self.isTypeSyntax(child) {
                bindScript(child, declaring: declaring)
            }
        case "pair_pattern":
            for child in target.children {
                if child.fieldName == "value" {
                    bindScript(child, declaring: declaring)
                } else if child.kind == "computed_property_name" {
                    walkScript(child)
                }
            }
        case "assignment_pattern", "object_assignment_pattern":
            target.children.filter { $0.fieldName == "right" }.forEach { walkScript($0) }
            target.children.filter { $0.fieldName == "left" }.forEach { bindScript($0, declaring: declaring) }
        case "required_parameter", "optional_parameter":
            target.children.filter { $0.fieldName == "value" }.forEach { walkScript($0) }
            target.children.filter { $0.fieldName == "pattern" }.forEach { bindScript($0, declaring: declaring) }
        case "comment":
            return
        default:
            walkScript(target)
        }
    }

    /// A class evaluates its decorators and `extends` clause where it is declared, and, like a closure, reads what
    /// its members capture. A declaration binds its name in the function; a class expression's name is its own.
    private mutating func walkScriptClass(_ node: SyntaxNode) {
        let name = node.firstChild(fieldName: "name")?.text
        if let name, node.kind != "class" {
            define(name, declaring: true)
        }
        var inner = LexicalWalker(language: language)
        if let name {
            inner.define(name, declaring: true)
        }
        for child in node.children {
            if child.fieldName == "body" {
                inner.walkScript(child)
            } else if child.kind == "class_heritage" || child.kind == "decorator" {
                walkScript(child)
            }
        }
        capture(inner)
    }

    private mutating func walkScriptClosure(_ node: SyntaxNode) {
        var inner = LexicalWalker(language: language)
        if node.kind != "method_definition", let name = node.firstChild(fieldName: "name") {
            // A named function expression can call itself by name.
            inner.define(name.text, declaring: true)
        }
        for child in node.children {
            switch child.fieldName {
            case "parameters":
                for parameter in child.children where parameter.isNamed {
                    inner.bindScript(parameter, declaring: true)
                }
            case "parameter":
                inner.bindScript(child, declaring: true)
            case "body":
                inner.walkScript(child)
            case "name":
                if child.kind == "computed_property_name" {
                    walkScript(child)
                }
            default:
                continue
            }
        }
        capture(inner)
    }
}
