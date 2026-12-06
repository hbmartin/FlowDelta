import SwiftTreeSitter

enum ScriptCommonJSAssignments {
    typealias ExportTarget = ScriptModuleFacts.ExportTarget
    private enum Destination: Hashable {
        case module, property(String), aliasProperty(String), aliasBinding
    }

    private struct Write {
        let destination: Destination
        let local: ExportTarget?
        let objectProperties: [String: [ExportTarget?]]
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
        in root: Node, using syntax: ScriptModuleSyntax, isModule: Bool
    ) -> (root: ExportTarget?, properties: [String: ExportTarget], hasWrites: Bool) {
        guard syntax.text.contains("exports") else { return (nil, [:], false) }
        var writes: [Write] = []
        let localNames = blockBindings(in: root, using: syntax)
        let rootNames = isModule ? localNames.union(hoistedBindings(in: root, using: syntax)) : localNames
        let shadowed = rootNames.intersection(["module", "exports", "undefined"])
        var pending = [Step.visit(root, direct: true, shadowed: shadowed)]
        while let step = pending.popLast() {
            switch step {
            case let .apply(assignment):
                writes.append(assignment)
            case let .visit(node, direct, shadowed):
                schedule(node, direct: direct, shadowed: shadowed, using: syntax, pending: &pending)
            }
        }
        let replacements = writes.filter { $0.destination == .module }
        let root = replacements.count == 1 ? replacements.first?.local : nil
        let surface = propertyExports(from: writes)
        return (root, surface.properties, surface.hasWrites)
    }

    private static func schedule(
        _ node: Node, direct: Bool, shadowed: Set<String>, using syntax: ScriptModuleSyntax, pending: inout [Step]
    ) {
        guard !opaqueNodes.contains(node.nodeType ?? "") else { return }
        let names = node.nodeType == "program" ? shadowed : shadowed.union(blockBindings(in: node, using: syntax))
        if let assignment = write(in: node, direct: direct, shadowed: names, using: syntax),
           !names.contains(assignment.receiver)
        {
            pending.append(.apply(assignment))
        }
        if let function = immediatelyInvokedFunction(in: node, using: syntax),
           let body = function.child(byFieldName: "body")
        {
            scheduleInvocation(
                node, function: function, body: body, direct: direct, shadowed: names, using: syntax, pending: &pending
            )
            return
        }
        let guaranteed = direct && transparentNodes.contains(node.nodeType ?? "")
        pending.append(contentsOf: syntax.namedChildren(of: node).reversed().map {
            .visit($0, direct: guaranteed, shadowed: names)
        })
    }

    private static func scheduleInvocation(
        _ call: Node,
        function: Node,
        body: Node,
        direct: Bool,
        shadowed: Set<String>,
        using syntax: ScriptModuleSyntax,
        pending: inout [Step]
    ) {
        let parameters = function.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
            ?? function.child(byFieldName: "parameter").map { [$0] } ?? []
        let name = syntax.name(function.child(byFieldName: "name")).map { [$0] } ?? []
        let parameterBindings = shadowed.union(parameters.flatMap(syntax.bindingNames)).union(name)
        let bodyBindings = parameterBindings.union(hoistedBindings(in: body, using: syntax))
        pending.append(.visit(body, direct: direct && !hasEarlyExit(body, using: syntax), shadowed: bodyBindings))
        let arguments = call.child(byFieldName: "arguments")
        let actuals = arguments.map(syntax.namedChildren(of:)) ?? []
        let firstSpread = actuals.firstIndex { $0.nodeType == "spread_element" } ?? Int.max
        for (offset, parameter) in parameters.enumerated().reversed() {
            let actual = actuals.indices.contains(offset) ? actuals[offset] : nil
            let certainty = offset >= firstSpread ? .possible : defaultExecution(
                with: actual, shadowed: shadowed, using: syntax
            )
            scheduleDefaults(
                parameter,
                certainty: certainty,
                direct: direct,
                shadowed: parameterBindings,
                pending: &pending
            )
        }
        if let arguments {
            pending.append(.visit(arguments, direct: direct, shadowed: shadowed))
        }
    }

    private enum DefaultExecution {
        case definite, possible, skipped
    }

    private static func defaultExecution(
        with argument: Node?, shadowed: Set<String>, using syntax: ScriptModuleSyntax
    ) -> DefaultExecution {
        guard let argument else { return .definite }
        if argument.nodeType == "parenthesized_expression", let inner = syntax.namedChildren(of: argument).first {
            return defaultExecution(with: inner, shadowed: shadowed, using: syntax)
        }
        if argument.nodeType == "unary_expression",
           argument.child(byFieldName: "operator")?.nodeType == "void"
        {
            return .definite
        }
        if syntax.spelling(argument) == "undefined", !shadowed.contains("undefined") {
            return .definite
        }
        return nonUndefinedArguments.contains(argument.nodeType ?? "") ? .skipped : .possible
    }

    private static func scheduleDefaults(
        _ parameter: Node, certainty: DefaultExecution, direct: Bool, shadowed: Set<String>, pending: inout [Step]
    ) {
        let pattern = parameter.child(byFieldName: "pattern") ?? parameter.child(byFieldName: "left") ?? parameter
        var nested = [pattern]
        var defaults: [Node] = []
        // A supplied object or array can still omit a destructured component.
        while let node = nested.popLast() {
            for index in 0 ..< node.namedChildCount {
                guard let child = node.namedChild(at: index) else { continue }
                if child.range == node.child(byFieldName: "right")?.range, [
                    "assignment_pattern",
                    "object_assignment_pattern"
                ]
                .contains(node.nodeType ?? "") {
                    defaults.append(child)
                } else {
                    nested.append(child)
                }
            }
        }
        for value in defaults.sorted(by: { $0.range.location > $1.range.location }) {
            pending.append(.visit(value, direct: false, shadowed: shadowed))
        }
        if certainty != .skipped,
           let value = parameter.child(byFieldName: "value") ?? parameter.child(byFieldName: "right")
        {
            pending.append(.visit(value, direct: direct && certainty == .definite, shadowed: shadowed))
        }
    }

    private static let nonUndefinedArguments: Set<String> = [
        "array", "arrow_function", "class", "false", "function_expression", "new_expression", "null", "number",
        "object", "regex", "string", "template_string", "true"
    ]

    private static let transparentNodes: Set<String> = [
        "arguments", "expression_statement", "lexical_declaration", "parenthesized_expression", "program",
        "statement_block", "variable_declaration", "variable_declarator"
    ]

    private static func immediatelyInvokedFunction(in node: Node, using syntax: ScriptModuleSyntax) -> Node? {
        guard node.nodeType == "call_expression", var callee = node.child(byFieldName: "function") else { return nil }
        while callee.nodeType == "parenthesized_expression", let nested = syntax.namedChildren(of: callee).first {
            callee = nested
        }
        return ["function_expression", "arrow_function"].contains(callee.nodeType ?? "") ? callee : nil
    }

    private static func blockBindings(in node: Node, using syntax: ScriptModuleSyntax) -> Set<String> {
        switch node.nodeType {
        case "program", "statement_block":
            return Set(syntax.namedChildren(of: node).flatMap { lexicalBindings(in: $0, using: syntax) })
        case "catch_clause":
            return Set(node.child(byFieldName: "parameter").map(syntax.bindingNames) ?? [])
        case "for_statement":
            return Set(node.child(byFieldName: "initializer").map { lexicalBindings(in: $0, using: syntax) } ?? [])
        case "for_in_statement":
            guard let kind = node.child(byFieldName: "kind")?.nodeType, kind == "let" || kind == "const",
                  let target = node.child(byFieldName: "left")
            else { return [] }
            return Set(syntax.bindingNames(target))
        case "switch_body":
            return Set(syntax.namedChildren(of: node).flatMap(syntax.namedChildren(of:))
                .flatMap { lexicalBindings(in: $0, using: syntax) })
        default:
            return []
        }
    }

    private static func lexicalBindings(in statement: Node, using syntax: ScriptModuleSyntax) -> [String] {
        switch statement.nodeType {
        case "lexical_declaration":
            declaratorNames(in: statement, using: syntax)
        case "function_declaration", "generator_function_declaration", "class_declaration":
            syntax.name(statement.child(byFieldName: "name")).map { [$0] } ?? []
        case "export_statement":
            statement.child(byFieldName: "declaration").map { lexicalBindings(in: $0, using: syntax) } ?? []
        case "import_statement":
            syntax.readImports(statement).flatMap { Array($0.0.names.keys) + Array($0.0.namespaces) }
        default:
            []
        }
    }

    private static func hoistedBindings(in body: Node, using syntax: ScriptModuleSyntax) -> Set<String> {
        var pending = [body]
        var names: Set<String> = []
        while let node = pending.popLast() {
            guard !opaqueNodes.contains(node.nodeType ?? "") else { continue }
            if node.nodeType == "variable_declaration" {
                names.formUnion(declaratorNames(in: node, using: syntax))
            } else if node.nodeType == "for_in_statement", node.child(byFieldName: "kind")?.nodeType == "var",
                      let target = node.child(byFieldName: "left")
            {
                names.formUnion(syntax.bindingNames(target))
            }
            pending.append(contentsOf: syntax.namedChildren(of: node))
        }
        return names
    }

    private static func declaratorNames(in statement: Node, using syntax: ScriptModuleSyntax) -> [String] {
        syntax.namedChildren(of: statement).compactMap { $0.child(byFieldName: "name") }.flatMap(syntax.bindingNames)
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

    private static func propertyExports(from writes: [Write]) -> (properties: [String: ExportTarget], hasWrites: Bool) {
        var alias = AliasState.attached
        var hasWrites = false
        var properties: [String: [ExportTarget?]] = [:]
        for write in writes {
            switch write.destination {
            case .module where write.guaranteed:
                hasWrites = true
                properties = write.objectProperties
                alias = .detached
            case .module:
                hasWrites = true
                properties = properties.mapValues { _ in [nil] }
                if alias != .detached {
                    alias = .uncertain
                }
            case .aliasBinding:
                alias = write.aliasAfterWrite ?? alias
            case let .property(name):
                hasWrites = true
                if write.guaranteed {
                    properties[name] = [write.local]
                } else {
                    properties[name, default: []].append(write.local)
                }
            case let .aliasProperty(name):
                if alias != .detached {
                    hasWrites = true
                    if alias == .attached, write.guaranteed {
                        properties[name] = [write.local]
                    } else {
                        properties[name, default: []].append(nil)
                    }
                }
            }
        }
        return (properties.compactMapValues { $0.count == 1 ? $0[0] : nil }, hasWrites)
    }

    private static func write(
        in node: Node, direct: Bool, shadowed: Set<String>, using syntax: ScriptModuleSyntax
    ) -> Write? {
        let declarator = node.nodeType == "variable_declarator"
        guard declarator || node.nodeType == "assignment_expression" || node
            .nodeType == "augmented_assignment_expression",
            let left = node.child(byFieldName: declarator ? "name" : "left"),
            let right = node.child(byFieldName: declarator ? "value" : "right"),
            let destination = destination(of: left, using: syntax)
        else { return nil }
        let guaranteed = direct && node.nodeType != "augmented_assignment_expression"
        let local = guaranteed && right.nodeType == "identifier" && syntax.referenceEnds(after: right)
            ? fileReference(right, shadowed: shadowed, using: syntax) : nil
        let properties = guaranteed && destination == .module
            ? objectProperties(of: right, shadowed: shadowed, using: syntax) : [:]
        let alias: AliasState? = if destination != .aliasBinding {
            nil
        } else if node.nodeType == "augmented_assignment_expression" {
            .uncertain
        } else {
            aliasState(after: right, guaranteed: guaranteed, shadowed: shadowed, using: syntax)
        }
        return Write(
            destination: destination,
            local: local,
            objectProperties: properties,
            guaranteed: guaranteed,
            aliasAfterWrite: alias
        )
    }

    private static func fileReference(
        _ value: Node,
        shadowed: Set<String>,
        using syntax: ScriptModuleSyntax
    ) -> ExportTarget? {
        guard let name = syntax.name(value) else { return nil }
        if !shadowed.contains(name) {
            return ExportTarget(name: name)
        }
        var parent = value.parent
        while let scope = parent, scope.nodeType != "program" {
            if blockBindings(in: scope, using: syntax).contains(name) {
                let candidates = syntax.namedChildren(of: scope).filter {
                    lexicalBindings(in: $0, using: syntax).contains(name)
                }
                guard candidates.count == 1, let function = candidates.first,
                      ["function_declaration", "generator_function_declaration"].contains(function.nodeType ?? ""),
                      !hasWrite(to: name, in: scope, using: syntax)
                else { return nil }
                let isRebound = hoistedBindings(in: scope, using: syntax).contains(name)
                return isRebound ? nil : ExportTarget(name: name, declarationOffset: function.range.location)
            }
            if opaqueNodes.contains(scope.nodeType ?? "") {
                let parameters = scope.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
                    ?? scope.child(byFieldName: "parameter").map { [$0] } ?? []
                if parameters.flatMap(syntax.bindingNames).contains(name)
                    || syntax.name(scope.child(byFieldName: "name")) == name
                    || scope.child(byFieldName: "body")
                    .map({ hoistedBindings(in: $0, using: syntax).contains(name) }) == true
                {
                    return nil
                }
            }
            parent = scope.parent
        }
        return nil
    }

    private static func hasWrite(to name: String, in scope: Node, using syntax: ScriptModuleSyntax) -> Bool {
        var pending = syntax.namedChildren(of: scope)
        while let node = pending.popLast() {
            if let target = node.child(byFieldName: "left") ?? node.child(byFieldName: "argument"),
               ["assignment_expression", "augmented_assignment_expression", "update_expression", "for_in_statement"]
               .contains(node.nodeType ?? ""), syntax.bindingNames(target).contains(name)
            {
                return true
            }
            pending.append(contentsOf: syntax.namedChildren(of: node))
        }
        return false
    }

    private static func objectProperties(
        of value: Node, shadowed: Set<String>, using syntax: ScriptModuleSyntax
    ) -> [String: [ExportTarget?]] {
        guard value.nodeType == "object", !value.hasError else { return [:] }
        var properties: [String: [ExportTarget?]] = [:]
        for child in syntax.namedChildren(of: value) {
            if child.nodeType == "shorthand_property_identifier", let name = syntax.name(child) {
                properties[name] = [fileReference(child, shadowed: shadowed, using: syntax)]
                continue
            }
            let key = child.child(byFieldName: "key") ?? child.child(byFieldName: "name")
            guard let name = syntax.name(key) else { return [:] }
            let value = child.child(byFieldName: "value")
            let local = value.flatMap {
                $0.nodeType == "identifier" ? fileReference($0, shadowed: shadowed, using: syntax) : nil
            }
            properties[name] = [local]
        }
        return properties
    }

    private static func aliasState(
        after value: Node, guaranteed: Bool, shadowed: Set<String>, using syntax: ScriptModuleSyntax
    ) -> AliasState? {
        switch destination(of: value, using: syntax) {
        case .module: return guaranteed && !shadowed.contains("module") ? .attached : .uncertain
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
