extension MemberReceiverBindings {
    static func constructorRoot(_ constructor: SyntaxNode) -> SyntaxNode? {
        MemberDeclarations.leaves(of: constructor).first
    }

    static func inferredLiteral(
        _ node: SyntaxNode?, language: SourceLanguage, shadows: (SyntaxNode) -> Bool = { _ in false }
    ) -> ReceiverTypeHint {
        guard let node else { return ReceiverTypeHint() }
        let constructor = node.kind == "new_expression" ? node.firstChild(fieldName: "constructor")
            : language == .python && node.kind == "call" ? node.firstChild(fieldName: "function") : nil
        if let constructor, let type = typeName(MemberDeclarations.leaves(of: constructor).map(\.text)),
           type.split(separator: ".").last?.first?.isUppercase == true,
           let root = constructorRoot(constructor), !shadows(root)
        {
            return ReceiverTypeHint(type: type)
        }
        if ["array", "list", "tuple", "set"].contains(node.kind) {
            let children = node.children.filter { $0.isNamed && !$0.kind.hasSuffix("comment") }
            let hints = Set(children.map { inferredLiteral($0, language: language, shadows: shadows).type })
            return ReceiverTypeHint(iteration: [hints.count == 1 ? hints.first.flatMap(\.self) : nil])
        }
        return ReceiverTypeHint()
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

    static func lexicalBinding(
        in candidates: [Binding], at offset: Int, in scope: Range<Int>? = nil, excluding excluded: Range<Int>? = nil
    ) -> Binding? {
        var best: Binding?
        for candidate in candidates.reversed() {
            guard candidate.from <= offset, offset < candidate.through,
                  let lexical = candidate.scriptScope, excluded != lexical, scope == nil || scope == lexical
            else { continue }
            if scope != nil {
                return candidate
            }
            if best?.scriptScope.map({ $0.count > lexical.count }) ?? true {
                best = candidate
            }
        }
        return best
    }
}
