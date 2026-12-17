import FlowDeltaCore

/// A call in a callable's body: the name it calls and how it names it.
struct CallSite: Hashable, Sendable {
    enum Shape: Hashable, Sendable {
        /// A bare call such as `N()`.
        case bare
        /// A member call such as `x.N()`: the UTF-16 offset in the file of N's token, which keys
        /// `MemberReads.receiverAt`, and the receiver's text when it is a plain identifier, such as a Go package
        /// or a Python module, or in Swift a dotted type name such as `Outer.Inner`, or in Rust the name that a
        /// receiver in parentheses or borrowed reads, such as `x` in `(&x).total()`.
        case member(nameOffset: Int, operand: String?)
        /// A Swift implicit member call such as `.N()`, whose type only the context gives.
        case implicitMember
    }

    let name: String
    let shape: Shape
    /// A Swift call's argument labels and trailing closures; nil in the other languages.
    let labels: CallLabels?
    /// A Go or Rust call's argument count; nil in the other languages.
    var arity: CallArity?
    /// Whether a Rust call names its callee by a path, such as `Cart::new()` or `cart::total()`, which passes a
    /// method's receiver as its first argument, rather than by a method call such as `cart.total()`.
    var isRustPath = false
    /// A Go type argument parsed in an index expression, whose spelling could also name a value.
    var goTypeIndex: String?
    var offset = 0
    var expectedType: String?
    /// Nil in the enclosing scope, even if the call is in a comprehension's first iterable.
    var pythonComprehensionTargets: Set<String>?

    /// Whether the call names its callee as a member of a receiver.
    var isMember: Bool {
        switch shape {
        case .member: true
        case .bare, .implicitMember: false
        }
    }
}

extension CallGraphBuilder {
    /// The calls in a callable's body in source order, outside the callables declared inside it.
    ///
    /// A call names its callee only when its callee expression is a name or a member access. A subscript or index
    /// (Swift reads `groups[key]` as a call with brackets), another call's result, a parenthesized expression, a
    /// closure, `super` or any other expression gives no call site.
    ///
    /// The walk keeps its own stack, so that however deeply the body nests it never runs out of the thread's.
    static func callSites(in body: SyntaxNode, language: SourceLanguage, returnType: String? = nil) -> [CallSite] {
        var sites: [CallSite] = []
        // The nodes still to visit, the next one last: each node's children go on in reverse, so that they come off
        // in source order.
        var pending = [CallContext(node: body, isRoot: true, expectedType: nil, returnType: returnType)]
        while let next = pending.popLast() {
            if !next.isRoot, nestedCallableKinds.contains(next.node.kind) {
                continue
            }
            if var site = callSite(of: next.node, language: language) {
                site.offset = next.node.range.start.utf16Offset
                site.expectedType = next.expectedType
                site.pythonComprehensionTargets = next.pythonScope?.targets
                sites.append(site)
            }
            if language == .rust, next.node.kind == "token_tree" {
                sites.append(contentsOf: rustMacroCallSites(in: next.node))
            }
            let children = next.node.children
            let annotations = language == .swift && next.node.kind == "property_declaration"
                ? swiftValueAnnotations(in: children) : [:]
            let comprehension = language == .python && PythonComprehension.kinds.contains(next.node.kind)
                ? ComprehensionChildren(children, enclosing: next.pythonScope?.targets) : nil
            for (index, child) in children.enumerated().reversed() {
                let isClosure = language == .swift && child.kind == "lambda_literal"
                let annotation = annotations[index]
                let type: String? = if language != .swift {
                    nil
                } else if let annotation, !isClosure {
                    annotation.text
                } else if next.node.kind == "control_transfer_statement", children.first?.text == "return" {
                    next.returnType
                } else {
                    nil
                }
                let result = isClosure
                    ? swiftFunctionResult(child.firstChild(fieldName: "type")) ?? swiftFunctionResult(annotation)
                    : next.returnType
                let scope = comprehension?.scope(for: child) ?? next.pythonScope?.scope(for: child)
                pending.append(CallContext(
                    node: child, isRoot: false, expectedType: type, returnType: result, pythonScope: scope
                ))
            }
        }
        return sites
    }

    private struct CallContext {
        let node: SyntaxNode
        let isRoot: Bool
        let expectedType: String?
        let returnType: String?
        var pythonScope: PythonCallScope?
    }

    private enum PythonCallScope {
        case comprehension(Set<String>)
        case firstClause(targets: Set<String>, enclosing: Set<String>?)

        var targets: Set<String> {
            switch self {
            case let .comprehension(targets), let .firstClause(targets, _): targets
            }
        }

        func scope(for child: SyntaxNode) -> Self? {
            switch self {
            case .comprehension:
                return self
            case let .firstClause(targets, enclosing):
                if child.fieldName == "right" {
                    return enclosing.map(Self.comprehension)
                }
                return .comprehension(targets)
            }
        }
    }

    private struct ComprehensionChildren {
        let firstClause: StableID?
        let targets: Set<String>
        let enclosing: Set<String>?

        init(_ children: [SyntaxNode], enclosing: Set<String>?) {
            let clauses = children.filter { $0.kind == "for_in_clause" }
            firstClause = clauses.first?.id
            var names = enclosing ?? []
            for clause in clauses {
                CallResolver.collectBindingTargets(of: clause, family: .python, into: &names)
            }
            targets = names
            self.enclosing = enclosing
        }

        func scope(for child: SyntaxNode) -> PythonCallScope {
            child.id == firstClause ? .firstClause(targets: targets, enclosing: enclosing) : .comprehension(targets)
        }
    }

    private static func swiftValueAnnotations(in children: [SyntaxNode]) -> [Int: SyntaxNode] {
        var annotations: [Int: SyntaxNode] = [:]
        var annotation: SyntaxNode?
        for (index, child) in children.enumerated() {
            if child.kind == "type_annotation" {
                annotation = child.children.last(where: isSwiftTypeSyntax)
            } else if !child.isNamed, child.text == "," {
                annotation = nil
            } else if child.fieldName == "value" {
                annotations[index] = annotation
            }
        }
        return annotations
    }

    private static func swiftFunctionResult(_ signature: SyntaxNode?) -> String? {
        guard let signature, ["function_type", "lambda_function_type"].contains(signature.kind),
              let arrow = signature.children.firstIndex(where: { !$0.isNamed && $0.text == "->" })
        else { return nil }
        return signature.children.dropFirst(arrow + 1).first(where: isSwiftTypeSyntax)?.text
    }

    private static func isSwiftTypeSyntax(_ node: SyntaxNode) -> Bool {
        node.isNamed && node.kind != "comment" && node.kind != "multiline_comment"
    }

    private static let nestedCallableKinds: Set<String> = [
        "function_declaration", "generator_function_declaration", "function_expression", "generator_function",
        "arrow_function", "method_definition", "function_definition", "lambda", "function_literal", "func_literal",
        "method_declaration", "initializer_declaration", "deinitializer_declaration", "subscript_declaration",
        "function_item", "closure_expression"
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
            goCallSite(of: node)
        case .rust:
            rustCallSite(of: node)
        }
    }

    /// A Go `call_expression` that calls a name or a package's or value's member, with its argument count.
    private static func goCallSite(of node: SyntaxNode) -> CallSite? {
        guard node.kind == "call_expression", !indexesValue(node),
              var site = callSite(callee: goInstantiatedCallee(node.firstChild(fieldName: "function")))
        else { return nil }
        if let function = node.firstChild(fieldName: "function"), function.kind == "index_expression",
           let index = function.firstChild(fieldName: "index")
        {
            site.goTypeIndex = goAmbiguousTypeName(index)
        }
        let arguments = node.firstChild(fieldName: "arguments")?.children.filter { $0.isNamed && $0.kind != "comment" }
        if let arguments {
            site.arity = CallArity(
                count: arguments.count,
                spreads: arguments.last?.kind == "variadic_argument",
                isOneCall: arguments.count == 1 && arguments.first?.kind == "call_expression"
            )
        }
        return site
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
                operand: simpleOperand(operand)
            ),
            labels: nil
        )
    }

    private static let memberNameKinds: Set<String> = [
        "property_identifier", "private_property_identifier", "identifier", "field_identifier"
    ]

    private static func simpleOperand(_ node: SyntaxNode?) -> String? {
        var parts: [String] = []
        var remaining = node
        while let attribute = remaining, attribute.kind == "attribute" {
            guard let name = attribute.firstChild(fieldName: "attribute"), name.kind == "identifier"
            else { return nil }
            parts.append(name.text)
            remaining = attribute.firstChild(fieldName: "object")
        }
        guard let remaining, remaining.kind == "identifier" else { return nil }
        parts.append(remaining.text)
        return parts.reversed().joined(separator: ".")
    }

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
            return CallSite(name: MemberReferences.identifier(callee.text), shape: .bare, labels: labels)
        case "navigation_expression":
            guard let name = callee.firstChild(fieldName: "suffix")?.firstChild(fieldName: "suffix"),
                  name.kind == "simple_identifier"
            else { return nil }
            return CallSite(
                name: MemberReferences.identifier(name.text),
                shape: .member(
                    nameOffset: name.range.start.utf16Offset,
                    operand: swiftOperand(callee.firstChild(fieldName: "target"))
                ),
                labels: labels
            )
        case "prefix_expression":
            guard callee.children.first?.text == ".", let name = callee.firstChild(fieldName: "target"),
                  name.kind == "simple_identifier"
            else { return nil }
            return CallSite(name: MemberReferences.identifier(name.text), shape: .implicitMember, labels: labels)
        default:
            return nil
        }
    }

    /// A Swift member call's receiver when it is a name, or a dotted type name such as `Outer.Inner`.
    private static func swiftOperand(_ target: SyntaxNode?) -> String? {
        guard let target else { return nil }
        if target.kind == "simple_identifier" {
            return MemberReferences.identifier(target.text)
        }
        let parts = target.text.split(separator: ".", omittingEmptySubsequences: false).map {
            MemberReferences.identifier(String($0))
        }
        let isTypeName = target.kind == "navigation_expression" && parts.allSatisfy { part in
            part.first?.isUppercase == true && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }
        return isTypeName ? parts.joined(separator: ".") : nil
    }

    /// The labels of a Swift call's parenthesized arguments, then its trailing closures: `{ } other: { }` passes an
    /// unlabeled closure and one labeled `other`. A function reference such as `callLocation(of:)`, which the
    /// grammar reads as a call, passes its labels.
    private static func swiftLabels(of suffix: SyntaxNode, arguments: SyntaxNode?) -> CallLabels {
        var labels = CallLabels()
        for argument in arguments?.children ?? [] where argument.kind == "value_argument" {
            let references = argument.children.filter { $0.fieldName == "reference_specifier" }
            if !references.isEmpty {
                labels.arguments.append(contentsOf: references.map { MemberReferences.identifier($0.text) })
                continue
            }
            let label = argument.firstChild(fieldName: "name").flatMap { $0.kind == "value_argument_label" ? $0 : nil }
            labels.arguments.append(label.map { MemberReferences.identifier($0.text) } ?? "_")
        }
        var pending: String?
        for child in suffix.children {
            if child.kind == "lambda_literal" {
                labels.trailingClosures.append(pending)
                pending = nil
            } else if child.fieldName == "name", child.kind == "simple_identifier" {
                pending = MemberReferences.identifier(child.text)
            }
        }
        return labels
    }

    /// The function a Go callee instantiates, or the callee itself. tree-sitter-go 0.25 reads `Pick[int]()` and
    /// `pkg.Generic[T]()` as index expressions, as it does `handlers[k]()`: an index that names a type (a
    /// predeclared type, a capitalized name or a package's capitalized name) instantiates its operand, and any other
    /// index, such as `k`, `0` or `"k"`, reads a value, so the call has no callee name.
    private static func goInstantiatedCallee(_ callee: SyntaxNode?) -> SyntaxNode? {
        guard let callee, callee.kind == "index_expression" else { return callee }
        guard let operand = callee.firstChild(fieldName: "operand"),
              let index = callee.firstChild(fieldName: "index")
        else { return nil }
        return goIndexNamesType(index) ? operand : nil
    }

    private static func goIndexNamesType(_ index: SyntaxNode) -> Bool {
        switch index.kind {
        case "identifier":
            goPredeclaredTypes.contains(index.text) || index.text.first?.isUppercase == true
        case "selector_expression":
            index.firstChild(fieldName: "operand")?.kind == "identifier"
                && index.firstChild(fieldName: "field")?.text.first?.isUppercase == true
        case "unary_expression", "parenthesized_expression":
            goInnerTypeIndex(index).map(goIndexNamesType) ?? false
        default:
            false
        }
    }

    private static func goAmbiguousTypeName(_ index: SyntaxNode) -> String? {
        if index.kind == "identifier" {
            return index.text
        }
        if index.kind == "selector_expression" {
            return index.firstChild(fieldName: "operand")?.text
        }
        return goInnerTypeIndex(index).flatMap(goAmbiguousTypeName)
    }

    private static func goInnerTypeIndex(_ index: SyntaxNode) -> SyntaxNode? {
        if index.kind == "unary_expression", index.firstChild(fieldName: "operator")?.text == "*" {
            return index.firstChild(fieldName: "operand")
        }
        if index.kind == "parenthesized_expression" {
            return index.children.first { $0.isNamed && $0.kind != "comment" }
        }
        return nil
    }

    /// Whether a Go call's bracketed arguments index a value rather than instantiate a generic function: the
    /// tree-sitter-go grammar can read `handlers[k]()` as `handlers` called with the type argument `k`. A type argument
    /// that is a lowercase name and not a predeclared type, such as `k`, is a value.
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
