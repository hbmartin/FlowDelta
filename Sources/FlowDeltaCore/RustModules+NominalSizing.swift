import SwiftTreeSitter

extension RustModules {
    enum NominalSizing: Hashable, Sendable {
        case sized
        /// The type of a struct's last field, and the parameters whose arguments it may name.
        case tail(String, parameters: [SizingParameter])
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
