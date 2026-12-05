extension MemberReceiverBindings {
    private static func elementType(
        of node: SyntaxNode, language: SourceLanguage, bindings: [String: [Binding]]
    ) -> String? {
        let hint = visibleBinding(node.text, at: node, in: bindings)?.hint ?? inferredLiteral(node, language: language)
        return hint.iteration?.first.flatMap(\.self)
    }

    static func collectSwift(
        _ node: SyntaxNode, through end: Int, into bindings: inout [String: [Binding]]
    ) {
        if node.kind == "lambda_literal", let body = node.children.first(where: { $0.kind == "statements" }),
           let signature = node.firstChild(fieldName: "type")
        {
            let range = body.range.start.utf16Offset ..< body.range.end.utf16Offset
            let parameters = signature.firstDescendant(kind: "lambda_function_type_parameters")
            for parameter in parameters?.children ?? [] where parameter.kind == "lambda_parameter" {
                guard let name = parameter.firstChild(fieldName: "name") else { continue }
                let leaves = MemberDeclarations.leaves(of: parameter)
                let colon = leaves.firstIndex { $0.text == ":" }
                let type = colon.flatMap {
                    typeName(leaves.dropFirst($0 + 1).map(\.text))
                }
                bindNested(
                    MemberReferences.identifier(name.text),
                    type: type,
                    explicitlyTyped: colon != nil,
                    in: range,
                    into: &bindings
                )
            }
            return
        }
        guard ["for_statement", "if_statement", "guard_statement", "while_statement"].contains(node.kind),
              let opening = node.children.firstIndex(where: { !$0.isNamed && $0.text == "{" }),
              let closing = node.children[(opening + 1)...].first(where: { !$0.isNamed && $0.text == "}" })
        else { return }
        let header = node.children[..<opening]
        for (index, child) in header.enumerated() {
            if child.fieldName == "item" {
                let start = node.firstChild(fieldName: "collection")?.range.end.utf16Offset
                    ?? node.children[opening].range.end.utf16Offset
                let range = start ..< closing.range.start.utf16Offset
                for name in MemberDeclarations.leaves(of: child) where name.fieldName == "bound_identifier" {
                    bindNested(MemberReferences.identifier(name.text), type: nil, in: range, into: &bindings)
                }
            } else if child.fieldName == "bound_identifier" {
                let following = header.dropFirst(index + 1)
                let initializer = following.first?.text == "=" ? following.dropFirst().first : child
                let source = initializer.flatMap { $0.kind == "simple_identifier" ? $0.text : nil }
                let offset = child.range.start.utf16Offset
                let type = source.flatMap {
                    bindings[MemberReferences.identifier($0)]?.last { $0.from <= offset && offset < $0.through }?.type
                }
                let name = MemberReferences.identifier(child.text)
                let start = initializer?.range.end.utf16Offset ?? child.range.end.utf16Offset
                if node.kind == "guard_statement" {
                    let otherwise = header.first { !$0.isNamed && $0.text == "else" }
                    let conditionEnd = otherwise?.range.start.utf16Offset ?? node.children[opening].range.start
                        .utf16Offset
                    bindNested(name, type: type, in: start ..< conditionEnd, into: &bindings)
                    bindNested(name, type: type, in: node.range.end.utf16Offset ..< end, into: &bindings)
                } else {
                    bindNested(name, type: type, in: start ..< closing.range.start.utf16Offset, into: &bindings)
                }
            }
        }
    }

    static func collectScript(
        _ node: SyntaxNode, through end: Int, language: SourceLanguage, into bindings: inout [String: [Binding]]
    ) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let range = body.range.start.utf16Offset ..< body.range.end.utf16Offset
        if node.kind == "for_in_statement" {
            collectScriptLoop(node, range: range, through: end, language: language, into: &bindings)
        }
        guard node.kind == "arrow_function" || node.kind == "function_expression" else { return }
        let parameters = node.firstChild(fieldName: "parameters")?.children.filter(\.isNamed)
            ?? node.firstChild(fieldName: "parameter").map { [$0] } ?? []
        for parameter in parameters {
            let pattern = parameter.firstChild(fieldName: "pattern") ?? parameter
            let annotation = parameter.firstChild(fieldName: "type")
            let hint = annotation.map {
                ReceiverTypeHint.read(MemberDeclarations.leaves(of: $0).map(\.text), language: language)
            } ?? ReceiverTypeHint()
            if pattern.kind == "identifier", hint.iteration != nil {
                addBinding(pattern.text, hint: hint, evidence: .annotated, in: range, into: &bindings)
            } else {
                bindScriptPattern(
                    pattern,
                    type: hint.type == "any" ? nil : hint.type,
                    explicitlyTyped: annotation != nil && hint.type != "any",
                    in: range,
                    into: &bindings
                )
            }
        }
    }

    private static func collectScriptLoop(
        _ node: SyntaxNode,
        range: Range<Int>,
        through end: Int,
        language: SourceLanguage,
        into bindings: inout [String: [Binding]]
    ) {
        guard let left = node.firstChild(fieldName: "left"),
              let right = node.firstChild(fieldName: "right") else { return }
        let type = node.firstChild(fieldName: "operator")?.text == "of"
            ? elementType(of: right, language: language, bindings: bindings) : nil
        if let declaration = node.firstChild(fieldName: "kind"), ["let", "const", "var"].contains(declaration.text) {
            bindScriptPattern(left, type: type, in: range, into: &bindings)
        } else if left.kind == "identifier" {
            let former = visibleBinding(left.text, at: right, in: bindings)
            guard language != .typescript || former?.hasAnnotation != true else { return }
            bindLoopTarget(left.text, type: type, former: former, body: range, through: end, into: &bindings)
        } else {
            bindScriptPattern(left, type: nil, explicitlyTyped: true, in: range, into: &bindings)
        }
    }

    static func collectPython(
        _ node: SyntaxNode, through end: Int, into bindings: inout [String: [Binding]]
    ) {
        if node.kind == "for_statement", let left = node.firstChild(fieldName: "left"),
           let right = node.firstChild(fieldName: "right"), let body = node.firstChild(fieldName: "body")
        {
            let type = left.kind == "identifier" ? elementType(of: right, language: .python, bindings: bindings) : nil
            for name in pythonTargets(left) {
                let former = visibleBinding(name, at: right, in: bindings)
                bindLoopTarget(
                    name,
                    type: type,
                    former: former,
                    body: body.range.utf16Range,
                    through: end,
                    into: &bindings
                )
            }
        }
        if ["list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression"]
            .contains(node.kind), let body = node.firstChild(fieldName: "body")
        {
            for clause in node.children where clause.kind == "for_in_clause" {
                guard let left = clause.firstChild(fieldName: "left"), let right = clause.firstChild(fieldName: "right")
                else { continue }
                let type = left
                    .kind == "identifier" ? elementType(of: right, language: .python, bindings: bindings) : nil
                for name in pythonTargets(left) {
                    bind(name, type: type, in: body.range.utf16Range, into: &bindings)
                    bind(
                        name,
                        type: type,
                        in: right.range.end.utf16Offset ..< node.range.end.utf16Offset,
                        into: &bindings
                    )
                }
            }
        }
    }

    private static func bindLoopTarget(
        _ name: String,
        type: String?,
        former: Binding?,
        body: Range<Int>,
        through end: Int,
        into bindings: inout [String: [Binding]]
    ) {
        bind(name, type: type, in: body, into: &bindings)
        bind(
            name,
            type: former?.type == type ? type : nil,
            in: body.upperBound ..< max(body.upperBound, end),
            into: &bindings
        )
    }

    private static func pythonTargets(_ node: SyntaxNode) -> [String] {
        if node.kind == "identifier" {
            return [node.text]
        }
        guard ["pattern_list", "tuple_pattern", "list_pattern", "list_splat_pattern"].contains(node.kind)
        else { return [] }
        return node.children.filter(\.isNamed).flatMap(pythonTargets)
    }

    static func bindScriptPattern(
        _ pattern: SyntaxNode,
        type: String?,
        explicitlyTyped: Bool = false,
        in range: Range<Int>,
        into bindings: inout [String: [Binding]]
    ) {
        switch pattern.kind {
        case "identifier", "shorthand_property_identifier_pattern":
            bindNested(pattern.text, type: type, explicitlyTyped: explicitlyTyped, in: range, into: &bindings)
        case "object_pattern", "array_pattern", "rest_pattern":
            for child in pattern.children where child.isNamed {
                bindScriptPattern(child, type: nil, in: range, into: &bindings)
            }
        case "assignment_pattern", "object_assignment_pattern", "pair_pattern":
            if let child = pattern.firstChild(fieldName: pattern.kind == "pair_pattern" ? "value" : "left") {
                bindScriptPattern(child, type: nil, in: range, into: &bindings)
            }
        default:
            break
        }
    }
}
