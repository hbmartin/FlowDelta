import SwiftTreeSitter

enum ScriptCommonJSAssignments {
    typealias ExportTarget = ScriptModuleFacts.ExportTarget
    private enum Destination: Hashable {
        case module, property(String), aliasProperty(String), aliasBinding
    }

    private struct Write {
        let destination: Destination
        let local: ExportTarget?
        let objectProperties: [String: Property]
        let guaranteed: Bool
        let aliasAfterWrite: AliasState?

        var receiver: String {
            switch destination {
            case .module, .property: "module"
            case .aliasProperty, .aliasBinding: "exports"
            }
        }
    }

    private struct Property {
        var targets: Set<ExportTarget?>
        var mayBeAccessor = false

        mutating func write(_ target: ExportTarget?, guaranteed: Bool) {
            if guaranteed {
                targets = [mayBeAccessor ? nil : target]
            } else {
                targets.insert(mayBeAccessor ? nil : target)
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

    /// The CommonJS export surface a file's writes leave.
    struct Surface {
        var root: ExportTarget?
        /// Each property with a single known value.
        var properties: [String: ExportTarget] = [:]
        var hasWrites = false
        /// Every property a write may have set, known value or not.
        var written: Set<String> = []
        /// A replacement may hide file declarations that would otherwise be eligible for fallback.
        var replaced = false
    }

    static func read(in root: Node, using syntax: ScriptModuleSyntax, isModule: Bool) -> Surface {
        guard syntax.text.contains("exports") else { return Surface() }
        var writes: [Write] = []
        let scopes = Scopes(root: root, syntax: syntax, isModule: isModule)
        let localNames = scopes.bindings(in: root)
        let rootNames = isModule ? localNames.union(scopes.hoisted(in: root)) : localNames
        let shadowed = rootNames.intersection(["module", "exports", "undefined"])
        var pending = [Step.visit(root, direct: true, shadowed: shadowed)]
        while let step = pending.popLast() {
            switch step {
            case let .apply(assignment):
                writes.append(assignment)
            case let .visit(node, direct, shadowed):
                schedule(node, direct: direct, shadowed: shadowed, scopes: scopes, pending: &pending)
            }
        }
        let replacements = writes.filter { $0.destination == .module }
        var surface = propertyExports(from: writes)
        surface.root = replacements.count == 1 ? replacements.first?.local : nil
        return surface
    }

    private static func schedule(
        _ node: Node, direct: Bool, shadowed: Set<String>, scopes: Scopes, pending: inout [Step]
    ) {
        let syntax = scopes.syntax
        guard !opaqueNodes.contains(node.nodeType ?? "") else { return }
        let bound = node.nodeType == "program" ? [] : scopes.bindings(in: node)
        let names = bound.isEmpty ? shadowed : shadowed.union(bound)
        if let assignment = write(in: node, direct: direct, shadowed: names, scopes: scopes),
           !names.contains(assignment.receiver)
        {
            pending.append(.apply(assignment))
        }
        if let function = immediatelyInvokedFunction(in: node, using: syntax),
           let body = function.child(byFieldName: "body")
        {
            scheduleInvocation(
                node, function: function, body: body, direct: direct, shadowed: names, scopes: scopes, pending: &pending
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
        scopes: Scopes,
        pending: inout [Step]
    ) {
        let syntax = scopes.syntax
        let parameters = function.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
            ?? function.child(byFieldName: "parameter").map { [$0] } ?? []
        let name = syntax.name(function.child(byFieldName: "name")).map { [$0] } ?? []
        let parameterBindings = shadowed.union(parameters.flatMap(syntax.bindingNames)).union(name)
        let bodyBindings = parameterBindings.union(scopes.hoisted(in: body))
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

    static let transparentNodes: Set<String> = [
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

    private static func propertyExports(from writes: [Write]) -> Surface {
        var alias = AliasState.attached
        var hasWrites = false
        var replaced = false
        var properties: [String: Property] = [:]
        for write in writes {
            switch write.destination {
            case .module where write.guaranteed:
                hasWrites = true
                properties = write.objectProperties
                alias = .detached
                replaced = true
            case .module:
                hasWrites = true
                replaced = true
                let existing = properties
                for name in Set(existing.keys).union(write.objectProperties.keys) {
                    let old = existing[name] ?? Property(targets: [nil])
                    let new = write.objectProperties[name] ?? Property(targets: [nil])
                    properties[name] = Property(
                        targets: old.targets.union(new.targets), mayBeAccessor: old.mayBeAccessor || new.mayBeAccessor
                    )
                }
                if alias != .detached {
                    alias = .uncertain
                }
            case .aliasBinding:
                alias = write.aliasAfterWrite ?? alias
            case let .property(name):
                hasWrites = true
                properties[name, default: Property(targets: [])].write(write.local, guaranteed: write.guaranteed)
            case let .aliasProperty(name):
                if alias != .detached {
                    hasWrites = true
                    let attached = alias == .attached
                    properties[name, default: Property(targets: [])].write(
                        attached ? write.local : nil, guaranteed: attached && write.guaranteed
                    )
                }
            }
        }
        return Surface(
            properties: properties.compactMapValues { property in
                guard property.targets.count == 1, let target = property.targets.first else { return nil }
                return target
            },
            hasWrites: hasWrites,
            written: Set(properties.keys),
            replaced: replaced
        )
    }

    private static func write(
        in node: Node, direct: Bool, shadowed: Set<String>, scopes: Scopes
    ) -> Write? {
        let syntax = scopes.syntax
        let declarator = node.nodeType == "variable_declarator"
        guard declarator || node.nodeType == "assignment_expression" || node
            .nodeType == "augmented_assignment_expression",
            let left = node.child(byFieldName: declarator ? "name" : "left"),
            let right = node.child(byFieldName: declarator ? "value" : "right"),
            let destination = destination(of: left, using: syntax)
        else { return nil }
        let factoryObject = destination == .module && !direct && !shadowed.contains("exports")
            ? commonJSFactoryObject(for: right, assignment: node, scopes: scopes) : nil
        let guaranteed = (direct || factoryObject != nil) && node.nodeType != "augmented_assignment_expression"
        let local = guaranteed && right.nodeType == "identifier" && syntax.referenceEnds(after: right)
            ? fileReference(right, shadowed: shadowed, scopes: scopes) : nil
        let properties: [String: Property]
        if destination == .module {
            let object = factoryObject ?? (right.nodeType == "identifier" ? scopes.stableObject(for: right) : right)
            properties = object.map { objectProperties(of: $0, scopes: scopes) } ?? [:]
        } else {
            properties = [:]
        }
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
        scopes: Scopes
    ) -> ExportTarget? {
        let syntax = scopes.syntax
        guard let name = syntax.name(value) else { return nil }
        if !shadowed.contains(name) {
            let declarations = scopes.declarations(in: scopes.root)[name] ?? []
            guard declarations.count <= 1 else { return nil }
            let declaration = declarations.first
            let initializer = declarations.isEmpty ? scopes.rootCallableInitializer(name, before: value) : nil
            if declarations.isEmpty, initializer == nil, scopes.hoisted(in: scopes.root).contains(name) {
                return nil
            }
            guard !scopes.mayRebindFunction(name, at: value, declaredIn: nil),
                  !scopes.mayWriteRootBinding(name, before: value, excluding: initializer)
            else { return nil }
            if let initializer {
                return ExportTarget(name: name, declarationOffset: initializer.range.location)
            }
            if let declaration, ["function_declaration", "generator_function_declaration"]
                .contains(declaration.nodeType ?? "")
            {
                return ExportTarget(name: name, declarationOffset: declaration.range.location)
            }
            return ExportTarget(name: name)
        }
        var parent = value.parent
        while let scope = parent, scope.nodeType != "program" {
            if scopes.bindings(in: scope).contains(name) {
                let candidates = scopes.declarations(in: scope)[name] ?? []
                guard candidates.count == 1, let function = candidates.first,
                      ["function_declaration", "generator_function_declaration"].contains(function.nodeType ?? ""),
                      !scopes.writes(in: scope).contains(name),
                      !scopes.mayRebindFunction(name, at: value, declaredIn: scope)
                else { return nil }
                let isRebound = scopes.hoisted(in: scope).contains(name)
                return isRebound ? nil : ExportTarget(name: name, declarationOffset: function.range.location)
            }
            if opaqueNodes.contains(scope.nodeType ?? "") {
                let parameters = scope.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
                    ?? scope.child(byFieldName: "parameter").map { [$0] } ?? []
                if parameters.flatMap(syntax.bindingNames).contains(name)
                    || syntax.name(scope.child(byFieldName: "name")) == name
                    || scope.child(byFieldName: "body")
                    .map({ Scopes.contains($0, value) && scopes.hoisted(in: $0).contains(name) }) == true
                {
                    return nil
                }
            }
            parent = scope.parent
        }
        return nil
    }

    /// A guarded UMD factory can supply an object surface when its sole return is an object literal.
    private static func commonJSFactoryObject(for value: Node, assignment: Node, scopes: Scopes) -> Node? {
        let syntax = scopes.syntax
        guard value.nodeType == "call_expression", let callee = value.child(byFieldName: "function"),
              let name = syntax.name(callee),
              let arguments = value.child(byFieldName: "arguments"), syntax.namedChildren(of: arguments).isEmpty
        else { return nil }
        var child = assignment
        var guardSeen = false
        while let parent = child.parent {
            switch parent.nodeType {
            case "if_statement" where !guardSeen:
                guard child == parent.child(byFieldName: "consequence"),
                      let condition = parent.child(byFieldName: "condition"),
                      isCommonJSGuard(condition, using: syntax)
                else { return nil }
                guardSeen = true
            case "function_expression", "arrow_function":
                guard guardSeen, let parameters = parent.child(byFieldName: "parameters"),
                      let wrapperBody = parent.child(byFieldName: "body"),
                      let call = parent.parent?.parent, immediatelyInvokedFunction(in: call, using: syntax) == parent,
                      let arguments = call.child(byFieldName: "arguments")
                else { return nil }
                let formals = syntax.namedChildren(of: parameters)
                let matches = formals.indices.filter { syntax.name(formals[$0]) == name }
                guard matches.count == 1, let index = matches.first else { return nil }
                let actuals = syntax.namedChildren(of: arguments)
                guard scopes.hasOriginalParameter(
                    name,
                    at: callee,
                    in: wrapperBody,
                    formals: formals,
                    actuals: actuals
                ),
                    actuals.indices.contains(index),
                    !actuals[...index].contains(where: { $0.nodeType == "spread_element" }),
                    ["function_expression", "arrow_function"].contains(actuals[index].nodeType ?? ""),
                    !syntax.children(of: actuals[index]).contains(where: { $0.nodeType == "async" }),
                    let body = actuals[index].child(byFieldName: "body"),
                    body.nodeType == "statement_block", let last = syntax.namedChildren(of: body).last,
                    last.nodeType == "return_statement",
                    let object = syntax.namedChildren(of: last).first, object.nodeType == "object",
                    !syntax.namedChildren(of: body).dropLast().contains(where: { hasEarlyExit($0, using: syntax) })
                else { return nil }
                return object
            case "statement_block", "expression_statement":
                break
            default:
                return nil
            }
            child = parent
        }
        return nil
    }

    private static func isCommonJSGuard(_ node: Node, using syntax: ScriptModuleSyntax) -> Bool {
        if node.nodeType == "parenthesized_expression", let inner = syntax.namedChildren(of: node).first {
            return isCommonJSGuard(inner, using: syntax)
        }
        guard node.nodeType == "binary_expression", let operation = node.child(byFieldName: "operator"),
              ["==", "==="].contains(operation.nodeType ?? ""), let left = node.child(byFieldName: "left"),
              let right = node.child(byFieldName: "right")
        else { return false }
        for (subject, literal) in [(left, right), (right, left)] {
            if literal.nodeType == "string", syntax.name(literal) == "object", subject.nodeType == "unary_expression",
               subject.child(byFieldName: "operator")?.nodeType == "typeof",
               syntax.name(subject.child(byFieldName: "argument")) == "exports"
            {
                return true
            }
        }
        return false
    }

    private static func objectProperties(of value: Node, scopes: Scopes) -> [String: Property] {
        let syntax = scopes.syntax
        guard value.nodeType == "object", !value.hasError else { return [:] }
        let shadowed = scopes.lexicalShadows(at: value)
        var generation = 0
        var properties: [String: (property: Property, generation: Int)] = [:]
        for child in syntax.namedChildren(of: value) {
            if child.nodeType == "shorthand_property_identifier", let name = syntax.name(child) {
                properties[name] = (
                    Property(targets: [fileReference(child, shadowed: shadowed, scopes: scopes)]),
                    generation
                )
                continue
            }
            let key = child.child(byFieldName: "key") ?? child.child(byFieldName: "name")
            let computed = key?.nodeType == "computed_property_name"
            let literal = key.flatMap { syntax.namedChildren(of: $0).first }
            let name = computed ? (literal?.nodeType == "string" ? syntax.name(literal) : nil) : syntax.name(key)
            guard let name else {
                generation += 1
                continue
            }
            if name == "__proto__", !computed, child.nodeType == "pair" {
                continue
            }
            let value = child.child(byFieldName: "value")
            let local = value.flatMap {
                $0.nodeType == "identifier" ? fileReference($0, shadowed: shadowed, scopes: scopes) : nil
            }
            let accessor = child.nodeType == "method_definition"
                && (0 ..< child.childCount).contains { ["get", "set"].contains(child.child(at: $0)?.nodeType ?? "") }
            properties[name] = (Property(targets: [local], mayBeAccessor: accessor), generation)
        }
        return properties.mapValues { entry in
            guard entry.generation == generation else {
                return Property(targets: [nil], mayBeAccessor: entry.property.mayBeAccessor)
            }
            return entry.property
        }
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

    static let opaqueNodes: Set<String> = [
        "ERROR", "ambient_declaration", "arrow_function", "class", "class_declaration", "function_declaration",
        "function_expression", "generator_function", "generator_function_declaration", "jsx_element",
        "jsx_self_closing_element", "method_definition", "regex", "string", "template_string"
    ]
}
