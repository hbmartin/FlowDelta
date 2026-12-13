import FlowDeltaCore

/// Rust items: functions, and methods inside `impl` and `trait` bodies; structs, enums, unions and traits as types;
/// module-level `const` and `static` items as bindings. An `impl` block and an inline `mod` are scopes but not
/// entities: an `impl Cart` names its items `Cart.…`, an `impl Display for Cart` names them `<Cart as Display>.…`
/// so that two traits' methods of one name stay apart, and both keep `Cart` as their container. A `mod tests`
/// qualifies the names of its items, `tests.…`, but is no container: a function in it is still free.
extension SourceEntityExtractor {
    static func classifyRust(
        _ node: SyntaxNode, insideCallable: Bool, isTypeMember: Bool
    ) -> DeclarationClassification? {
        switch node.kind {
        case "function_item":
            .callable(kind: isTypeMember ? .method : .function, identifier: "identifier")
        case "function_signature_item" where isTypeMember:
            .callable(kind: .method, identifier: "identifier")
        case "struct_item", "enum_item", "union_item", "trait_item":
            .type(identifier: "type_identifier")
        case "const_item" where !insideCallable, "static_item" where !insideCallable && !isTypeMember:
            .binding(identifier: "identifier")
        default:
            nil
        }
    }

    /// Records the items declared directly in an `impl` or `trait` body as its members.
    static func recordRustTypeMembers(of node: SyntaxNode, into members: inout Set<StableID>) {
        guard node.kind == "impl_item" || node.kind == "trait_item",
              let body = node.firstChild(fieldName: "body")
        else { return }
        for child in body.children where child.isNamed {
            members.insert(child.id)
        }
    }

    /// The containers inside an `impl` block or an inline `mod`, which declare no entity of their own.
    static func rustContainerOnlyScope(of node: SyntaxNode, containers: [String]) -> [String]? {
        switch node.kind {
        case "impl_item":
            guard let type = node.firstChild(fieldName: "type") else { return containers }
            let parameters = Set(node.firstChild(fieldName: "type_parameters")?.children.compactMap {
                $0.firstChild(fieldName: "name")?.text
            } ?? [])
            let generic = type.firstChild(fieldName: "type_arguments")?.children.filter(\.isNamed) ?? []
            let owner = !generic.isEmpty && generic.allSatisfy { parameters.contains($0.text) }
                ? type.firstChild(fieldName: "type")?.text ?? rustTypeName(of: type)
                : type.text.filter { !$0.isWhitespace }
            guard let trait = node.firstChild(fieldName: "trait") else { return containers + [owner] }
            let traitName = trait.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return containers + ["<\(owner) as \(traitName)>"]
        case "mod_item":
            guard node.firstChild(fieldName: "body") != nil, let name = node.firstChild(fieldName: "name") else {
                return nil
            }
            return containers + [moduleMarker + name.text]
        default:
            return nil
        }
    }

    /// Marks a module among the containers, which a name can never start with.
    private static let moduleMarker = "mod "

    /// How a container qualifies the names inside it: a module by its name.
    static func rustQualifier(_ container: String) -> String {
        if container.hasPrefix(moduleMarker) {
            return String(container.dropFirst(moduleMarker.count))
        }
        if let qualified = RustModules.qualifiedTrait(in: container) {
            let owner = RustModules.pathSegments(qualified.owner).last ?? qualified.owner
            return "<\(owner) as \(qualified.trait)>"
        }
        return RustModules.pathSegments(container).last ?? container
    }

    /// The types among the containers, without modules: `Cart` for a trait implementation's `<Cart as Display>`.
    static func rustContainerPath(_ containers: [String]) -> [String] {
        containers.filter { !$0.hasPrefix(moduleMarker) }.map { container in
            guard container.hasPrefix("<"), let separator = container.range(of: " as ") else { return container }
            return String(container[container.index(after: container.startIndex) ..< separator.lowerBound])
        }
    }

    /// The name of the type an `impl` implements for, without references, pointers, paths and type arguments:
    /// `Stack` for `&mut Stack<T>` or `crate::stack::Stack<T>`.
    static func rustTypeName(of type: SyntaxNode) -> String {
        var current = type
        while true {
            switch current.kind {
            case "generic_type", "reference_type", "pointer_type":
                guard let inner = current.firstChild(fieldName: "type") else { return current.text }
                current = inner
            case "scoped_type_identifier":
                guard let name = current.firstChild(fieldName: "name") else { return current.text }
                current = name
            default:
                return current.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
    }
}
