import SwiftTreeSitter

extension RustModules {
    enum NominalSizing: Hashable, Sendable {
        case sized
        /// The type of a struct's last field or an alias's target, and the parameters whose arguments it may name.
        case tail(String, parameters: [SizingParameter])
    }

    /// A type alias, which no entity records, with what its declaration says about its size.
    struct SizingDeclaration: Hashable, Sendable {
        /// The inline modules the declaration is in, then its name.
        let path: [String]
        let offset: Int
        let sizing: NominalSizing?
    }

    /// Records what a module's struct, enum, union or alias says about its size. A `type` item in a trait or an
    /// impl is an associated type, which no path names.
    static func recordSizing(
        of node: Node,
        in module: [String],
        written: (Node) -> String,
        gatesField: (Node) -> Bool,
        into facts: inout FileFacts
    ) {
        guard let kind = node.nodeType, ["struct_item", "enum_item", "union_item", "type_item"].contains(kind),
              let parent = node.parent, parent.nodeType == "source_file" || parent.parent?.nodeType == "mod_item",
              let name = node.child(byFieldName: "name")
        else { return }
        switch kind {
        case "struct_item":
            facts.nominalSizing[node.range.location] = structSizing(
                of: node, written: written, configurationGatesField: gatesField
            )
        case "type_item":
            facts.sizingDeclarations.append(SizingDeclaration(
                path: module + [identifier(written(name))],
                offset: node.range.location,
                sizing: aliasSizing(of: node, written: written)
            ))
        default:
            facts.nominalSizing[node.range.location] = .sized
        }
    }

    /// A type or const parameter, in the order of the arguments that fill it. Lifetimes fill no slot.
    struct SizingParameter: Hashable, Sendable {
        /// A type parameter's name, or nil for a const parameter.
        let name: String?
        /// The type an omitted argument takes, which may name an earlier parameter.
        let defaultType: String?
    }

    /// Only the last field decides a struct's size, so the struct is unknown only when a configuration may leave
    /// out its last field and make an earlier one last.
    static func structSizing(
        of node: Node, written: (Node) -> String, configurationGatesField: (Node) -> Bool
    ) -> NominalSizing? {
        guard !node.hasError else { return nil }
        guard let body = node.child(byFieldName: "body") else { return .sized }
        let ordered = body.nodeType == "ordered_field_declaration_list"
        var field = body.namedChild(at: 0)
        var tail: Node?
        var gatesNext = false
        var gatesTail = false
        while let current = field {
            switch current.nodeType {
            case "field_declaration":
                tail = current.child(byFieldName: "type")
                (gatesTail, gatesNext) = (gatesNext, false)
            case "attribute_item":
                gatesNext = gatesNext || configurationGatesField(current)
            case "visibility_modifier", "line_comment", "block_comment":
                break
            default:
                guard ordered else { return nil }
                tail = current
                (gatesTail, gatesNext) = (gatesNext, false)
            }
            field = current.nextNamedSibling
        }
        guard !gatesTail, !gatesNext else { return nil }
        guard let tail else { return .sized }
        return .tail(written(tail), parameters: sizingParameters(of: node, written: written))
    }

    /// An alias has the size of its target, with its arguments in place of its parameters.
    private static func aliasSizing(of node: Node, written: (Node) -> String) -> NominalSizing? {
        guard !node.hasError, let target = node.child(byFieldName: "type") else { return nil }
        return .tail(written(target), parameters: sizingParameters(of: node, written: written))
    }

    private static func sizingParameters(of node: Node, written: (Node) -> String) -> [SizingParameter] {
        var parameters: [SizingParameter] = []
        var next = node.child(byFieldName: "type_parameters")?.namedChild(at: 0)
        while let parameter = next {
            switch parameter.nodeType {
            case "type_parameter":
                parameters.append(SizingParameter(
                    name: parameter.child(byFieldName: "name").map { identifier(written($0)) },
                    defaultType: parameter.child(byFieldName: "default_type").map(written)
                ))
            case "const_parameter":
                parameters.append(SizingParameter(name: nil, defaultType: nil))
            default: break
            }
            next = parameter.nextNamedSibling
        }
        return parameters
    }
}
