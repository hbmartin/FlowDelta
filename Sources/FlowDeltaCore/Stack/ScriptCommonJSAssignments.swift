import SwiftTreeSitter

enum ScriptCommonJSAssignments {
    private enum Destination: Hashable {
        case module, property(String), aliasProperty(String), aliasBinding
    }

    private struct Write {
        let destination: Destination
        let local: String?
        let offset: Int
        let guaranteed: Bool
        let aliasAfterWrite: AliasState?
    }

    private enum AliasState {
        case attached, detached, uncertain
    }

    static func read(in root: Node, using syntax: ScriptModuleSyntax) -> (root: String?, properties: [String: String]) {
        guard syntax.text.contains("exports") else { return (nil, [:]) }
        var writes: [Write] = []
        var pending = [(root, true)]
        while let (node, direct) = pending.popLast() {
            if let assignment = write(in: node, direct: direct, using: syntax) {
                writes.append(assignment)
            }
            guard !opaqueNodes.contains(node.nodeType ?? "") else { continue }
            let guaranteed = direct && ["program", "statement_block", "expression_statement", "variable_declaration"]
                .contains(node.nodeType ?? "")
            pending.append(contentsOf: syntax.namedChildren(of: node).reversed().map { ($0, guaranteed) })
        }
        let module = writes.filter { $0.destination == .module }
        let root = module.count == 1 ? module.first?.local : nil
        return (root, propertyExports(from: writes.sorted { $0.offset < $1.offset }))
    }

    private static func propertyExports(from writes: [Write]) -> [String: String] {
        var alias = AliasState.attached
        var properties: [String: [String?]] = [:]
        for write in writes {
            switch write.destination {
            case .module where write.guaranteed:
                properties.removeAll(keepingCapacity: true)
                alias = .detached
            case .module:
                properties = properties.mapValues { _ in [nil] }
                if alias != .detached {
                    alias = .uncertain
                }
            case .aliasBinding:
                alias = write.aliasAfterWrite ?? alias
            case let .property(name):
                properties[name, default: []].append(write.local)
            case let .aliasProperty(name):
                if alias != .detached {
                    properties[name, default: []].append(alias == .attached ? write.local : nil)
                }
            }
        }
        return properties.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    private static func write(in node: Node, direct: Bool, using syntax: ScriptModuleSyntax) -> Write? {
        let declarator = node.nodeType == "variable_declarator"
        guard declarator || node.nodeType == "assignment_expression" || node
            .nodeType == "augmented_assignment_expression",
            let left = node.child(byFieldName: declarator ? "name" : "left"),
            let right = node.child(byFieldName: declarator ? "value" : "right"),
            let destination = destination(of: left, using: syntax)
        else { return nil }
        let guaranteed = direct && node.nodeType != "augmented_assignment_expression"
        let isDirectReference = guaranteed && right.nodeType == "identifier" && syntax.referenceEnds(after: right)
        let alias: AliasState? = if destination != .aliasBinding {
            nil
        } else if node.nodeType == "augmented_assignment_expression" {
            .uncertain
        } else {
            aliasState(after: right, guaranteed: guaranteed, using: syntax)
        }
        return Write(
            destination: destination,
            local: isDirectReference ? syntax.name(right) : nil,
            offset: node.range.location,
            guaranteed: guaranteed,
            aliasAfterWrite: alias
        )
    }

    private static func aliasState(after value: Node, guaranteed: Bool, using syntax: ScriptModuleSyntax)
        -> AliasState?
    {
        switch destination(of: value, using: syntax) {
        case .module: return guaranteed ? .attached : .uncertain
        case .aliasBinding: return nil
        default: break
        }
        guard guaranteed else { return .uncertain }
        return detachedValues.contains(value.nodeType ?? "") ? .detached : .uncertain
    }

    private static let detachedValues: Set<String> = [
        "array", "arrow_function", "false", "function_expression", "null", "number", "object", "string", "true"
    ]

    private static func destination(of left: Node, using syntax: ScriptModuleSyntax) -> Destination? {
        if left.nodeType == "identifier", syntax.name(left) == "exports" {
            return .aliasBinding
        }
        guard let (object, property) = syntax.staticMember(left) else { return nil }
        if object.nodeType == "identifier", syntax.name(object) == "module", property == "exports" {
            return .module
        }
        if let (module, key) = syntax.staticMember(object),
           module.nodeType == "identifier", syntax.name(module) == "module", key == "exports"
        {
            return .property(property)
        }
        if object.nodeType == "identifier", syntax.name(object) == "exports" {
            return .aliasProperty(property)
        }
        return nil
    }

    private static let opaqueNodes: Set<String> = [
        "ERROR", "ambient_declaration", "arrow_function", "class", "class_declaration", "function_declaration",
        "function_expression", "generator_function", "generator_function_declaration", "jsx_element",
        "jsx_self_closing_element", "method_definition", "regex", "string", "template_string"
    ]
}
