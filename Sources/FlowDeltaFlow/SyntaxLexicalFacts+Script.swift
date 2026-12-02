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

    /// Nested declarations bind their name; their bodies run later.
    private static let scriptDeclarationKinds: Set<String> = [
        "function_declaration", "generator_function_declaration", "class_declaration", "abstract_class_declaration"
    ]

    /// Syntax that holds no variable: member and property names, labels, literals and types.
    private static let scriptNameKinds: Set<String> = [
        "property_identifier", "private_property_identifier", "statement_identifier", "comment", "string", "number",
        "regex", "this", "super", "class", "enum_declaration", "break_statement", "continue_statement"
    ]

    mutating func walkScript(_ node: SyntaxNode) {
        let kind = node.kind
        if kind == "identifier" || kind == "shorthand_property_identifier" {
            use(node.text)
        } else if Self.scriptNameKinds.contains(kind) || Self.isTypeSyntax(node) {
            return
        } else if Self.scriptConstructKinds.contains(kind) {
            walkConstruct(node)
        } else if Self.scriptClosureKinds.contains(kind) {
            walkScriptClosure(node)
        } else if Self.scriptDeclarationKinds.contains(kind) {
            if let name = node.firstChild(fieldName: "name"), name.kind == "identifier" {
                define(name.text, declaring: true)
            }
        } else {
            walkScriptExpression(node)
        }
    }

    private mutating func walkScriptExpression(_ node: SyntaxNode) {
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
        case "augmented_assignment_expression":
            node.children.filter { $0.fieldName == "right" }.forEach { walkScript($0) }
            node.children.filter { $0.fieldName == "left" }.forEach { readAndWrite($0) }
        case "update_expression":
            node.children.filter { $0.fieldName == "argument" }.forEach { readAndWrite($0) }
        default:
            node.children.forEach { walkScript($0) }
        }
    }

    /// `x += 1` and `x++` read `x` before writing it; a member or subscript target only reads its operands.
    private mutating func readAndWrite(_ target: SyntaxNode) {
        walkScript(target)
        if target.kind == "identifier" {
            define(target.text)
        }
    }

    // MARK: Headers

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
