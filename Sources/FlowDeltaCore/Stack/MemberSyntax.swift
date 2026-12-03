/// The syntax that declares a member, by language, for `MemberReferences`.
enum MemberSyntax {
    /// The member names a declaration in a type's own body declares, or none when the node is not a member
    /// declaration.
    static func typeMembers(declaredBy node: SyntaxNode, language: SourceLanguage) -> [String] {
        switch language {
        case .swift:
            swiftMembers(declaredBy: node)
        case .typescript:
            node.kind == "public_field_definition" || node.kind == "property_signature"
                ? texts(of: node, field: "name")
                : []
        case .javascript:
            node.kind == "field_definition" ? texts(of: node, field: "property") : []
        case .python:
            node.kind == "assignment" && node.firstChild(fieldName: "left")?.kind == "identifier"
                ? texts(of: node, field: "left")
                : []
        case .go:
            switch node.kind {
            case "field_declaration", "method_elem", "method_spec": texts(of: node, field: "name")
            default: []
            }
        }
    }

    /// The member a method's assignment to `self.name` or `this.name` declares, or none.
    static func assignedMembers(declaredBy node: SyntaxNode, language: SourceLanguage) -> [String] {
        switch language {
        case .python:
            guard node.kind == "assignment", let left = node.firstChild(fieldName: "left"), left.kind == "attribute",
                  left.firstChild(fieldName: "object")?.text == "self"
            else { return [] }
            return texts(of: left, field: "attribute")
        case .typescript, .javascript:
            guard node.kind == "assignment_expression", let left = node.firstChild(fieldName: "left"),
                  left.kind == "member_expression", left.firstChild(fieldName: "object")?.kind == "this"
            else { return [] }
            return texts(of: left, field: "property")
        case .swift, .go:
            return []
        }
    }

    /// A property's bound names, or an enum entry's case names.
    private static func swiftMembers(declaredBy node: SyntaxNode) -> [String] {
        switch node.kind {
        case "property_declaration", "protocol_property_declaration":
            node.children.filter { $0.fieldName == "name" }.compactMap { pattern in
                pattern.descendants.first { $0.fieldName == "bound_identifier" }?.text
                    ?? pattern.firstDescendant(kind: "simple_identifier")?.text
            }
        case "enum_entry":
            node.children.filter { $0.fieldName == "name" && $0.kind == "simple_identifier" }.map(\.text)
        default:
            []
        }
    }

    private static func texts(of node: SyntaxNode, field: String) -> [String] {
        node.children.filter { $0.fieldName == field }.map(\.text)
    }
}
