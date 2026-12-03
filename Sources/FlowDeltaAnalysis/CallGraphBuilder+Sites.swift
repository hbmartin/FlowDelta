import FlowDeltaCore

/// A call in a callable's body: the name it calls and how it names it.
struct CallSite: Hashable, Sendable {
    enum Shape: Hashable, Sendable {
        /// A bare call such as `N()`.
        case bare
        /// A member call such as `x.N()`: the UTF-16 offset in the file of N's token, which keys
        /// `MemberReads.receiverAt`, and the receiver's text when it is a plain identifier, such as a Go package
        /// or a Python module.
        case member(nameOffset: Int, operand: String?)
        /// A Swift implicit member call such as `.N()`, whose type only the context gives.
        case implicitMember
    }

    let name: String
    let shape: Shape
    /// A Swift call's argument labels and trailing closures; nil in the other languages.
    let labels: CallLabels?

    /// Whether the call names its callee as a member of a receiver.
    var isMember: Bool {
        switch shape {
        case .member: true
        case .bare, .implicitMember: false
        }
    }
}

/// The labels a Swift call passes its arguments with, which tell overloads apart.
struct CallLabels: Hashable, Sendable {
    /// Each argument's label in parentheses, or `_` for an unlabeled argument.
    var arguments: [String] = []
    /// One entry per trailing closure: nil for the first, which takes no label, and then each later one's label.
    var trailingClosures: [String?] = []

    /// Whether a callable whose parameters have these labels (`_` for none) takes exactly these arguments, with
    /// each trailing closure filling the next parameter.
    func matches(_ parameters: [String]) -> Bool {
        guard parameters.count == arguments.count + trailingClosures.count,
              parameters.prefix(arguments.count).elementsEqual(arguments)
        else { return false }
        return trailingClosures.enumerated().allSatisfy { offset, label in
            label.map { parameters[arguments.count + offset] == $0 } ?? true
        }
    }
}

extension CallGraphBuilder {
    /// The calls in a callable's body in source order, outside the callables declared inside it.
    ///
    /// A call names its callee only when its callee expression is a name or a member access. A subscript or index
    /// (Swift reads `groups[key]` as a call with brackets), another call's result, a parenthesized expression, a
    /// closure, `super` or any other expression gives no call site.
    static func callSites(in body: SyntaxNode, language: SourceLanguage) -> [CallSite] {
        var sites: [CallSite] = []
        func visit(_ node: SyntaxNode, isRoot: Bool) {
            if !isRoot, nestedCallableKinds.contains(node.kind) {
                return
            }
            if let site = callSite(of: node, language: language) {
                sites.append(site)
            }
            for child in node.children {
                visit(child, isRoot: false)
            }
        }
        visit(body, isRoot: true)
        return sites
    }

    private static let nestedCallableKinds: Set<String> = [
        "function_declaration", "generator_function_declaration", "function_expression", "generator_function",
        "arrow_function", "method_definition", "function_definition", "lambda", "function_literal", "func_literal",
        "method_declaration", "initializer_declaration", "deinitializer_declaration", "subscript_declaration"
    ]

    /// The call site a node is, or nil when it is no call or its callee names nothing.
    static func callSite(of node: SyntaxNode, language: SourceLanguage) -> CallSite? {
        switch language {
        case .swift:
            swiftCallSite(of: node)
        case .typescript, .javascript:
            switch node.kind {
            case "call_expression": callSite(callee: node.firstChild(fieldName: "function"))
            case "new_expression": callSite(callee: node.firstChild(fieldName: "constructor"))
            default: nil
            }
        case .python:
            node.kind == "call" ? callSite(callee: node.firstChild(fieldName: "function")) : nil
        case .go:
            node.kind == "call_expression" && !indexesValue(node)
                ? callSite(callee: node.firstChild(fieldName: "function"))
                : nil
        }
    }

    /// A TypeScript, JavaScript, Python or Go callee: an identifier, or a member access whose name is TS/JS
    /// `member_expression.property`, Python `attribute.attribute` or Go `selector_expression.field`.
    private static func callSite(callee: SyntaxNode?) -> CallSite? {
        guard let callee else { return nil }
        if callee.kind == "identifier" {
            return CallSite(name: callee.text, shape: .bare, labels: nil)
        }
        let (name, operand): (SyntaxNode?, SyntaxNode?) = switch callee.kind {
        case "member_expression":
            (callee.firstChild(fieldName: "property"), callee.firstChild(fieldName: "object"))
        case "attribute":
            (callee.firstChild(fieldName: "attribute"), callee.firstChild(fieldName: "object"))
        case "selector_expression":
            (callee.firstChild(fieldName: "field"), callee.firstChild(fieldName: "operand"))
        default:
            (nil, nil)
        }
        guard let name, memberNameKinds.contains(name.kind) else { return nil }
        return CallSite(
            name: name.text,
            shape: .member(
                nameOffset: name.range.start.utf16Offset,
                operand: operand?.kind == "identifier" ? operand?.text : nil
            ),
            labels: nil
        )
    }

    private static let memberNameKinds: Set<String> = [
        "property_identifier", "private_property_identifier", "identifier", "field_identifier"
    ]

    /// A Swift `call_expression` whose callee is a name, a member access (named by its `navigation_suffix`) or an
    /// implicit member such as `.make`. A call with brackets is a subscript.
    private static func swiftCallSite(of node: SyntaxNode) -> CallSite? {
        guard node.kind == "call_expression", let callee = node.children.first,
              let suffix = node.children.first(where: { $0.kind == "call_suffix" })
        else { return nil }
        let arguments = suffix.children.first { $0.kind == "value_arguments" }
        if arguments?.children.first?.text == "[" {
            return nil
        }
        let labels = swiftLabels(of: suffix, arguments: arguments)
        switch callee.kind {
        case "simple_identifier":
            return CallSite(name: callee.text, shape: .bare, labels: labels)
        case "navigation_expression":
            guard let name = callee.firstChild(fieldName: "suffix")?.firstChild(fieldName: "suffix"),
                  name.kind == "simple_identifier"
            else { return nil }
            let target = callee.firstChild(fieldName: "target")
            return CallSite(
                name: name.text,
                shape: .member(
                    nameOffset: name.range.start.utf16Offset,
                    operand: target?.kind == "simple_identifier" ? target?.text : nil
                ),
                labels: labels
            )
        case "prefix_expression":
            guard callee.children.first?.text == ".", let name = callee.firstChild(fieldName: "target"),
                  name.kind == "simple_identifier"
            else { return nil }
            return CallSite(name: name.text, shape: .implicitMember, labels: labels)
        default:
            return nil
        }
    }

    /// The labels of a Swift call's parenthesized arguments, then its trailing closures: `{ } other: { }` passes an
    /// unlabeled closure and one labeled `other`.
    private static func swiftLabels(of suffix: SyntaxNode, arguments: SyntaxNode?) -> CallLabels {
        var labels = CallLabels()
        for argument in arguments?.children ?? [] where argument.kind == "value_argument" {
            let label = argument.firstChild(fieldName: "name").flatMap { $0.kind == "value_argument_label" ? $0 : nil }
            labels.arguments.append(label?.text ?? "_")
        }
        var pending: String?
        for child in suffix.children {
            if child.kind == "lambda_literal" {
                labels.trailingClosures.append(pending)
                pending = nil
            } else if child.fieldName == "name", child.kind == "simple_identifier" {
                pending = child.text
            }
        }
        return labels
    }

    /// The parameter labels of a Swift callable's qualified name, such as `["_", "with"]` for
    /// `Frame.outer(_ value: Int,with handler: () -> Void)`: each parameter's first word, which is its label or
    /// `_`. Generic parameters, which the extractor lists as `<T>`, are no parameters. Nil without a parameter clause.
    static func parameterLabels(ofQualifiedName name: String) -> [String]? {
        guard let open = name.firstIndex(of: "("), name.last == ")" else { return nil }
        let clause = name[name.index(after: open) ..< name.index(before: name.endIndex)]
        var parameters: [Substring] = []
        var depth = 0
        var start = clause.startIndex
        for index in clause.indices {
            switch clause[index] {
            case "(", "[", "<", "{": depth += 1
            case ")", "]", ">", "}": depth = max(depth - 1, 0)
            case "," where depth == 0:
                parameters.append(clause[start ..< index])
                start = clause.index(after: index)
            default: break
            }
        }
        parameters.append(clause[start...])
        return parameters.compactMap { parameter in
            let trimmed = parameter.drop { $0 == " " }
            guard !trimmed.isEmpty, !trimmed.hasPrefix("<") else { return nil }
            return trimmed.prefix { $0 != ":" }.split(separator: " ").first.map(String.init)
        }
    }

    /// Whether a Go call's bracketed arguments index a value rather than instantiate a generic function:
    /// tree-sitter-go reads `handlers[k]()` as `handlers` called with the type argument `k`. A type argument that is
    /// a lowercase name and not a predeclared type, such as `k`, is a value.
    private static func indexesValue(_ call: SyntaxNode) -> Bool {
        guard let arguments = call.firstChild(fieldName: "type_arguments") else { return false }
        return arguments.children.contains { element in
            let named = element.kind == "type_elem" ? element.children.filter(\.isNamed) : [element]
            guard named.count == 1, let only = named.first, only.kind == "type_identifier" else { return false }
            return only.text.first?.isLowercase == true && !goPredeclaredTypes.contains(only.text)
        }
    }

    private static let goPredeclaredTypes: Set<String> = [
        "any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32", "float64", "int", "int8",
        "int16", "int32", "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr"
    ]
}
