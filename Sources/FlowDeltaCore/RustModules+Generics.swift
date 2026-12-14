import SwiftTreeSitter

extension RustModules {
    static func arrayLengthLiteral(_ spelling: String) -> UInt64? {
        var digits = spelling.filter { $0 != "_" }
        if digits.hasSuffix("usize") {
            digits.removeLast("usize".count)
        }
        guard digits.first?.isNumber == true else { return nil }
        switch digits.prefix(2) {
        case "0x": return UInt64(digits.dropFirst(2), radix: 16)
        case "0o": return UInt64(digits.dropFirst(2), radix: 8)
        case "0b": return UInt64(digits.dropFirst(2), radix: 2)
        default: return UInt64(digits)
        }
    }

    static func genericBounds(of node: Node, written: (Node) -> String) -> Set<ImplBound> {
        var candidates: [Node] = []
        var parameter = node.child(byFieldName: "type_parameters")?.namedChild(at: 0)
        while let item = parameter {
            candidates.append(item)
            parameter = item.nextNamedSibling
        }
        var child = node.namedChild(at: 0)
        while let item = child {
            if item.nodeType == "where_clause" {
                var predicate = item.namedChild(at: 0)
                while let condition = predicate {
                    candidates.append(condition)
                    predicate = condition.nextNamedSibling
                }
                break
            }
            child = item.nextNamedSibling
        }
        var bounds: Set<ImplBound> = []
        for candidate in candidates {
            guard let subject = candidate.child(byFieldName: "left") ?? candidate.child(byFieldName: "name"),
                  let list = candidate.child(byFieldName: "bounds")
            else { continue }
            var child = list.namedChild(at: 0)
            while let bound = child {
                if !(bound.nodeType ?? "").hasSuffix("comment") {
                    bounds.insert(.init(subject: written(subject), bound: written(bound)))
                }
                child = bound.nextNamedSibling
            }
        }
        return bounds
    }
}
