import SwiftTreeSitter

enum ScriptCommonJSAssignments {
    private enum Destination: Hashable {
        case module, property(String), aliasProperty(String), aliasBinding
    }

    private struct Write {
        let destination: Destination
        let local: String?
        let objectProperties: [String: [String?]]
        let guaranteed: Bool
        let aliasAfterWrite: AliasState?

        var receiver: String {
            switch destination {
            case .module, .property: "module"
            case .aliasProperty, .aliasBinding: "exports"
            }
        }
    }

    private enum AliasState {
        case attached, detached, uncertain
    }

    private enum Step {
        case visit(Node, direct: Bool, shadowed: Set<String>)
        case apply(Write)
    }

    static func read(
        in root: Node, using syntax: ScriptModuleSyntax
    ) -> (root: String?, properties: [String: String], hasWrites: Bool) {
        guard syntax.text.contains("exports") else { return (nil, [:], false) }
        var writes: [Write] = []
        var pending = [Step.visit(root, direct: true, shadowed: [])]
        while let step = pending.popLast() {
            switch step {
            case let .apply(assignment):
                writes.append(assignment)
            case let .visit(node, direct, shadowed):
                schedule(node, direct: direct, shadowed: shadowed, using: syntax, pending: &pending)
            }
        }
        let module = writes.filter { $0.destination == .module }
        let root = module.count == 1 ? module.first?.local : nil
        return (root, propertyExports(from: writes), !writes.isEmpty)
    }

    private static func schedule(
        _ node: Node, direct: Bool, shadowed: Set<String>, using syntax: ScriptModuleSyntax, pending: inout [Step]
    ) {
        guard !opaqueNodes.contains(node.nodeType ?? "") else { return }
        if let assignment = write(in: node, direct: direct, using: syntax), !shadowed.contains(assignment.receiver) {
            pending.append(.apply(assignment))
        }
        if let function = immediatelyInvokedFunction(in: node, using: syntax),
           let body = function.child(byFieldName: "body")
        {
            let parameters = function.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
                ?? function.child(byFieldName: "parameter").map { [$0] } ?? []
            let names = Set(parameters.flatMap(syntax.bindingNames))
                .union(function.child(byFieldName: "name").flatMap(syntax.name).map { [$0] } ?? [])
                .union(declaredBindings(in: body, using: syntax))
            pending.append(.visit(
                body, direct: direct && !hasEarlyExit(body, using: syntax), shadowed: shadowed.union(names)
            ))
            if let arguments = node.child(byFieldName: "arguments") {
                pending.append(.visit(arguments, direct: false, shadowed: shadowed))
            }
            return
        }
        let guaranteed = direct && ["program", "statement_block", "expression_statement", "variable_declaration"]
            .contains(node.nodeType ?? "")
        pending.append(contentsOf: syntax.namedChildren(of: node).reversed().map {
            .visit($0, direct: guaranteed, shadowed: shadowed)
        })
    }

    private static func immediatelyInvokedFunction(in node: Node, using syntax: ScriptModuleSyntax) -> Node? {
        guard node.nodeType == "call_expression", var callee = node.child(byFieldName: "function") else { return nil }
        while callee.nodeType == "parenthesized_expression", let nested = syntax.namedChildren(of: callee).first {
            callee = nested
        }
        return ["function_expression", "arrow_function"].contains(callee.nodeType ?? "") ? callee : nil
    }

    private static func declaredBindings(in body: Node, using syntax: ScriptModuleSyntax) -> Set<String> {
        Set(syntax.namedChildren(of: body).flatMap { statement -> [String] in
            switch statement.nodeType {
            case "variable_declaration", "lexical_declaration":
                syntax.namedChildren(of: statement).compactMap { $0.child(byFieldName: "name") }
                    .flatMap(syntax.bindingNames)
            case "function_declaration", "class_declaration":
                syntax.name(statement.child(byFieldName: "name")).map { [$0] } ?? []
            default:
                []
            }
        })
    }

    private static func hasEarlyExit(_ body: Node, using syntax: ScriptModuleSyntax) -> Bool {
        var pending = [body]
        while let node = pending.popLast() {
            if ["return_statement", "throw_statement", "await_expression"].contains(node.nodeType ?? "") {
                return true
            }
            if !opaqueNodes.contains(node.nodeType ?? "") {
                pending.append(contentsOf: syntax.namedChildren(of: node))
            }
        }
        return false
    }

    private static func propertyExports(from writes: [Write]) -> [String: String] {
        var alias = AliasState.attached
        var properties: [String: [String?]] = [:]
        for write in writes {
            switch write.destination {
            case .module where write.guaranteed:
                properties = write.objectProperties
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
            objectProperties: guaranteed && destination == .module ? objectProperties(of: right, using: syntax) : [:],
            guaranteed: guaranteed,
            aliasAfterWrite: alias
        )
    }

    private static func objectProperties(of value: Node, using syntax: ScriptModuleSyntax) -> [String: [String?]] {
        guard value.nodeType == "object", !value.hasError else { return [:] }
        var properties: [String: [String?]] = [:]
        for child in syntax.namedChildren(of: value) {
            if child.nodeType == "shorthand_property_identifier", let name = syntax.name(child) {
                properties[name, default: []].append(name)
                continue
            }
            let key = child.child(byFieldName: "key") ?? child.child(byFieldName: "name")
            guard let name = syntax.name(key) else { return [:] }
            let value = child.child(byFieldName: "value")
            properties[name, default: []].append(value?.nodeType == "identifier" ? syntax.name(value) : nil)
        }
        return properties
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
