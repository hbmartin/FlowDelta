import SwiftTreeSitter

extension RustModules {
    enum NominalSizing: Hashable, Sendable {
        case sized
        /// A nil parameter occupies a const argument slot. Lifetimes are omitted from both lists.
        case tail(String, typeParameters: [String?])
    }

    static func structSizing(
        of node: Node, written: (Node) -> String, configurationGatesField: (Node) -> Bool
    ) -> NominalSizing? {
        guard !node.hasError else { return nil }
        guard let body = node.child(byFieldName: "body") else { return .sized }
        let ordered = body.nodeType == "ordered_field_declaration_list"
        var field = body.namedChild(at: 0)
        var tail: Node?
        while let current = field {
            switch current.nodeType {
            case "field_declaration":
                tail = current.child(byFieldName: "type")
            case "attribute_item":
                if configurationGatesField(current) {
                    return nil
                }
            case "visibility_modifier", "line_comment", "block_comment":
                break
            default:
                guard ordered else { return nil }
                tail = current
            }
            field = current.nextNamedSibling
        }
        guard let tail else { return .sized }
        return .tail(written(tail), typeParameters: sizingParameterSlots(of: node, written: written))
    }

    private static func sizingParameterSlots(of node: Node, written: (Node) -> String) -> [String?] {
        var parameters: [String?] = []
        var next = node.child(byFieldName: "type_parameters")?.namedChild(at: 0)
        while let parameter = next {
            switch parameter.nodeType {
            case "type_parameter":
                parameters.append(parameter.child(byFieldName: "name").map { identifier(written($0)) })
            case "const_parameter":
                parameters.append(nil)
            default: break
            }
            next = parameter.nextNamedSibling
        }
        return parameters
    }
}
