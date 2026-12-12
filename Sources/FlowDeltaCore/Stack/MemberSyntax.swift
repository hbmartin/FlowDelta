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
        case .rust:
            // A struct's named fields and an enum's variants; a tuple struct's fields have no names.
            switch node.kind {
            case "field_declaration", "enum_variant": texts(of: node, field: "name")
            default: []
            }
        }
    }

    /// Whether a declaration in a Swift type's body declares members of the type itself rather than of its instances:
    /// an enum case, or a property whose modifiers before its name include `static` or `class`. Only these can an
    /// implicit member expression such as `.empty` name.
    static func declaresTypeMembers(_ node: SyntaxNode, language: SourceLanguage) -> Bool {
        guard language == .swift else { return false }
        guard node.kind != "enum_entry" else { return true }
        return node.children.prefix { $0.fieldName != "name" }.contains { child in
            MemberDeclarations.leaves(of: child).contains { $0.text == "static" || $0.text == "class" }
        }
    }

    /// Whether a method's assignments can declare members in the language: in Python, TypeScript and JavaScript.
    static func declaresAssignedMembers(_ language: SourceLanguage) -> Bool {
        switch language {
        case .python, .typescript, .javascript: true
        case .swift, .go, .rust: false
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
        case .swift, .go, .rust:
            return []
        }
    }

    /// The tokens that declare one member of a declaration, without its value, computed body or raw value, so that
    /// changing those alone keeps the member's signature.
    static func signature(of name: String, declaredBy node: SyntaxNode, language: SourceLanguage) -> [String] {
        var parts = node.children
        if language == .swift, node.kind == "enum_entry" {
            // An entry such as `case a = 1, b` declares several cases; each has its own segment.
            var segment: [SyntaxNode] = []
            for child in node.children {
                if child.text == ",", !child.isNamed {
                    if segment.contains(where: { $0.fieldName == "name" && $0.text == name }) {
                        break
                    }
                    segment = []
                } else {
                    segment.append(child)
                }
            }
            parts = segment.filter(\.isNamed)
        }
        var tokens = parts.filter { child in
            !valueFields.contains(child.fieldName ?? "") && !(child.text == "=" && !child.isNamed)
        }.flatMap { MemberDeclarations.leaves(of: $0).map(\.text) }
        if language == .swift, node.kind == "property_declaration" {
            if let computed = node.children.first(where: { $0.kind == "computed_property" }) {
                let setters = computed.children.filter { $0.kind == "computed_setter" }.compactMap { setter in
                    setter.children.first { $0.kind == "setter_specifier" }?.text
                }
                tokens += setters
            } else if !parts.contains(where: { $0.kind == "type_annotation" }),
                      let value = node.firstChild(fieldName: "value"),
                      let inferred = inferredType(of: value, language: language)
            {
                tokens.append(inferred)
            }
        }
        if language == .typescript, node.kind == "public_field_definition", node.firstChild(fieldName: "type") == nil,
           let value = node.firstChild(fieldName: "value"), let inferred = inferredType(of: value, language: language)
        {
            tokens.append(inferred)
        }
        return tokens
    }

    static func propertyType(
        declaredBy node: SyntaxNode,
        language: SourceLanguage,
        infer: Bool,
        inType: Bool,
        inStaticMethod: Bool,
        constructor: ((SyntaxNode) -> ReceiverTypeHint)?,
        scriptAnnotation: ((SyntaxNode) -> ReceiverTypeHint)?
    ) -> MemberPropertyType? {
        guard propertyKinds.contains(node.kind) else { return nil }
        if language == .swift, node.children.filter({ $0.fieldName == "name" }).count != 1 {
            return nil
        }
        let annotation = node.firstChild(fieldName: "type") ?? node.children.first { $0.kind == "type_annotation" }
        let value = node.firstChild(fieldName: "value") ?? node.firstChild(fieldName: "right")
        let isStatic = declaresTypeMembers(node, language: language) || isStaticField(node)
            || language == .python && inType || inStaticMethod
        let annotationTokens = annotation.map { MemberDeclarations.leaves(of: $0).map(\.text) }
        let hint = if let annotation, let scriptAnnotation {
            scriptAnnotation(annotation)
        } else if let annotationTokens {
            ReceiverTypeHint.read(annotationTokens, language: language)
        } else if let value, infer {
            constructor?(value) ?? ReceiverTypeHint(type: constructorType(of: value, language: language))
        } else {
            ReceiverTypeHint()
        }
        return MemberPropertyType(
            name: hint.type,
            pythonImport: hint.pythonImport,
            scriptClass: hint.scriptClass,
            isStatic: isStatic,
            isExplicit: annotation != nil,
            pythonInstanceAnnotation: language == .python && inType
                && annotationTokens.map { !$0.prefix { $0 != "[" }.contains("ClassVar") } == true,
            pythonAnnotationOnly: language == .python && inType && annotation != nil && value == nil
                && annotationTokens.map { !$0.prefix { $0 != "[" }.contains("ClassVar") } == true
        )
    }

    static func isStaticField(_ node: SyntaxNode) -> Bool {
        node.children.contains { $0.kind == "static" && !$0.isNamed }
    }

    private static let propertyKinds: Set<String> = [
        "assignment", "assignment_expression", "field_declaration", "field_definition", "property_declaration",
        "property_signature", "protocol_property_declaration", "public_field_definition"
    ]

    private static func constructorType(
        of value: SyntaxNode, language: SourceLanguage
    ) -> String? {
        let constructor: SyntaxNode? = switch (language, value.kind) {
        case (.go, "composite_literal"): value.firstChild(fieldName: "type")
        case (.swift, "call_expression"): value.children.first
        case (.typescript, "new_expression"),
             (.javascript, "new_expression"): value.firstChild(fieldName: "constructor")
        case (.python, "call"): value.firstChild(fieldName: "function")
        case (.rust, "struct_expression"): value.firstChild(fieldName: "name")
        default: nil
        }
        guard let constructor, let type = ReceiverTypeHint.read(
            MemberDeclarations.leaves(of: constructor).map(\.text),
            language: language
        ).type,
            type.split(separator: ".").last?.first?.isUppercase == true
        else { return nil }
        return type
    }

    private static func inferredType(of value: SyntaxNode, language: SourceLanguage) -> String? {
        switch value.kind {
        case "integer_literal", "real_literal", "boolean_literal", "nil", "number", "string", "true", "false":
            return value.kind == "true" || value.kind == "false" ? "boolean" : value.kind
        case "line_string_literal", "multi_line_string_literal", "raw_string_literal", "template_string":
            return "string"
        case "call_expression", "new_expression":
            let constructor = language == .swift ? value.children.first : value.firstChild(fieldName: "constructor")
            guard let name = constructor?.text, name.first?.isUppercase == true,
                  MemberReferences.isIdentifier(name)
            else { return nil }
            return name
        default:
            return nil
        }
    }

    /// The UTF-16 offsets of the member names that plain assignments in the node write, such as `x` in `self.x = 1`.
    /// A compound assignment such as `self.x += 1` reads its member too, so it is not among them.
    static func writtenMembers(
        in node: SyntaxNode,
        language: SourceLanguage,
        outside excluded: [SourceRange]
    ) -> Set<Int> {
        var result: Set<Int> = []
        func visit(_ node: SyntaxNode) {
            if MemberDeclarations.isInside(node, excluded) {
                return
            }
            for target in assignmentTargets(of: node, language: language) {
                if language == .typescript, target.firstChild(fieldName: "object")?.kind != "this" {
                    continue
                }
                let tokens = MemberDeclarations.leaves(of: target)
                guard tokens.count >= 2, let member = tokens.last, member.isNamed,
                      tokens[tokens.count - 2].text == "." || tokens[tokens.count - 2].text == "?."
                else { continue }
                result.insert(member.range.start.utf16Offset)
            }
            node.children.forEach(visit)
        }
        visit(node)
        return result
    }

    /// A TypeScript or JavaScript destructuring that reads members of a value, such as `const {a, b: c} = value`.
    struct Destructuring {
        /// The members it reads, in source order.
        let members: [String]
        /// The expression whose members it reads.
        let value: SyntaxNode
    }

    /// The destructurings in the node that read members: a declarator such as `const {a, b: c, d = 1} = value` and
    /// an assignment such as `({a} = value)`, each reading its shorthand names, its plain keys and the names it
    /// gives defaults. A rest pattern, a computed or quoted key and the names inside a nested pattern read nothing,
    /// and a parameter's pattern has no value to read from.
    static func destructuredMembers(
        in node: SyntaxNode,
        language: SourceLanguage,
        outside excluded: [SourceRange]
    ) -> [Destructuring] {
        guard language == .typescript || language == .javascript else { return [] }
        var result: [Destructuring] = []
        func visit(_ node: SyntaxNode) {
            if MemberDeclarations.isInside(node, excluded) {
                return
            }
            let parts: (pattern: SyntaxNode?, value: SyntaxNode?) = switch node.kind {
            case "variable_declarator": (node.firstChild(fieldName: "name"), node.firstChild(fieldName: "value"))
            case "assignment_expression": (node.firstChild(fieldName: "left"), node.firstChild(fieldName: "right"))
            default: (nil, nil)
            }
            if let pattern = parts.pattern, pattern.kind == "object_pattern", let value = parts.value {
                result.append(Destructuring(members: patternMembers(of: pattern), value: value))
            }
            node.children.forEach(visit)
        }
        visit(node)
        return result
    }

    /// The members an object pattern names at its own level.
    private static func patternMembers(of pattern: SyntaxNode) -> [String] {
        pattern.children.compactMap { property in
            let name: SyntaxNode? = switch property.kind {
            case "shorthand_property_identifier_pattern": property
            case "pair_pattern": property.firstChild(fieldName: "key")
            case "object_assignment_pattern": property.firstChild(fieldName: "left")
            default: nil
            }
            guard let name, name.kind == "shorthand_property_identifier_pattern" || name.kind == "property_identifier"
            else { return nil }
            return name.text
        }
    }

    /// The fields that hold a declaration's value rather than its signature.
    private static let valueFields: Set<String> = ["value", "computed_value", "right", "raw_value"]

    /// The expressions a plain assignment assigns to, or none when the node is not one.
    private static func assignmentTargets(of node: SyntaxNode, language: SourceLanguage) -> [SyntaxNode] {
        let left: SyntaxNode? = switch language {
        case .swift:
            node.kind == "assignment" && node.firstChild(fieldName: "operator")?.text == "="
                ? node.firstChild(fieldName: "target")
                : nil
        case .go:
            node.kind == "assignment_statement" && node.firstChild(fieldName: "operator")?.text == "="
                ? node.firstChild(fieldName: "left")
                : nil
        case .python:
            node.kind == "assignment" ? node.firstChild(fieldName: "left") : nil
        case .typescript, .javascript, .rust:
            node.kind == "assignment_expression" ? node.firstChild(fieldName: "left") : nil
        }
        guard let left else { return [] }
        switch left.kind {
        case "expression_list", "pattern_list", "tuple_pattern", "list_pattern":
            return left.children.filter(\.isNamed)
        default:
            return [left]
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
