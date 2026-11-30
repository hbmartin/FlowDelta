import FlowDeltaCore

/// Lexical type parameters that can shadow the names of changed entities.
enum TypeParameterScope {
    static func supports(_ language: SourceLanguage) -> Bool {
        switch language {
        case .swift, .go, .typescript: true
        case .javascript, .python: false
        }
    }

    static func enclosingParameters(
        for bodies: Set<StableID>,
        in root: SyntaxNode,
        language: SourceLanguage,
        swiftExtensionParameters: [String: Set<String>] = [:]
    ) -> [StableID: Set<String>] {
        var byBody: [StableID: Set<String>] = [:]
        func visit(_ node: SyntaxNode, bound: Set<String>) {
            if bodies.contains(node.id) {
                byBody[node.id] = bound
            }
            var enclosing = bound.union(parameters(of: node, language: language))
            if language == .swift,
               node.kind == "class_declaration",
               node.firstChild(fieldName: "declaration_kind")?.text == "extension",
               let name = node.firstChild(fieldName: "name")?.text,
               let inherited = swiftExtensionParameters[swiftQualifiedName(name)]
            {
                enclosing.formUnion(inherited)
            }
            for child in node.children {
                visit(child, bound: parameters(for: child, in: node, inheriting: enclosing, language: language))
            }
        }
        visit(root, bound: [])
        return byBody
    }

    static func swiftQualifiedName(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined()
    }

    static func parameters(of node: SyntaxNode, language: SourceLanguage) -> Set<String> {
        if language == .go, node.kind == "method_declaration" {
            return goReceiverParameters(in: node)
        }
        let listKind = language == .go ? "type_parameter_list" : "type_parameters"
        guard let list = node.children.first(where: { $0.kind == listKind }) else { return [] }
        return Set(list.children.flatMap { bindingNodes(in: $0, language: language).map(\.text) })
    }

    static func parameters(
        for child: SyntaxNode, in parent: SyntaxNode, inheriting bound: Set<String>, language: SourceLanguage
    ) -> Set<String> {
        guard language == .typescript else { return bound }
        if parent.kind == "conditional_type", child.fieldName == "consequence",
           let right = parent.firstChild(fieldName: "right")
        {
            return bound.union(inferred(in: right))
        }
        if parent.kind == "mapped_type_clause", child.fieldName == "alias",
           let name = parent.firstChild(fieldName: "name")
        {
            return bound.union([name.text])
        }
        if parent.kind == "index_signature", child.kind != "mapped_type_clause",
           let clause = parent.children.first(where: { $0.kind == "mapped_type_clause" }),
           let name = clause.firstChild(fieldName: "name")
        {
            return bound.union([name.text])
        }
        return bound
    }

    static func isBinding(_ node: SyntaxNode, in parent: SyntaxNode, language: SourceLanguage) -> Bool {
        bindingNodes(in: parent, language: language).contains { $0.id == node.id }
    }

    private static func bindingNodes(in node: SyntaxNode, language: SourceLanguage) -> [SyntaxNode] {
        switch (language, node.kind) {
        case (.typescript, "type_parameter"), (.typescript, "mapped_type_clause"), (.go, "type_parameter_declaration"):
            node.children.filter { $0.fieldName == "name" }
        case (.typescript, "infer_type"):
            node.children.first(where: \.isNamed).map { [$0] } ?? []
        case (.swift, "type_parameter"):
            swiftParameter(in: node).map { [$0] } ?? []
        default:
            []
        }
    }

    private static func swiftParameter(in node: SyntaxNode) -> SyntaxNode? {
        let name = node.children.first { $0.kind == "type_identifier" || $0.kind == "type_parameter_pack" }
        if let name, name.kind == "type_parameter_pack" {
            return name.firstDescendant(kind: "type_identifier")
        }
        return name
    }

    private static func goReceiverParameters(in method: SyntaxNode) -> Set<String> {
        let arguments = method.firstChild(fieldName: "receiver")?.firstDescendant(kind: "type_arguments")
        let names = arguments?.children.filter(\.isNamed).compactMap { node in
            node.kind == "type_identifier" ? node.text : node.firstDescendant(kind: "type_identifier")?.text
        }
        return Set(names ?? [])
    }

    private static func inferred(in node: SyntaxNode) -> [String] {
        switch node.kind {
        case "conditional_type":
            []
        case "infer_type":
            node.children.first(where: \.isNamed).map { [$0.text] } ?? []
        default:
            node.children.flatMap(inferred)
        }
    }
}
