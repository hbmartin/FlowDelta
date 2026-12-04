/// The names an entity binds, and the members a Swift method reads through implicit `self`, such as `width` in
/// `return width * 2` inside a `Panel` method, for `MemberReferences` and call resolution.
///
/// Both ignore scope: a name bound anywhere in a body is bound everywhere in it. So a binding hides every bare read of
/// its name in the body, which can miss a link, such as a read of `width` outside a closure that binds its own
/// `width`. It can also add one: an edit that removes that closure uncovers the outside read, which then starts
/// reading `width` although the code reads it as before.
package enum MemberImplicitReads {
    /// The names an entity binds: the identifiers of its declaration header and its parameter names, and in Swift
    /// every name its body binds:
    /// - pattern names, as in local `let` and `var` declarations, `if`, `guard` and `while` bindings, `for` items, and
    ///   `case` and `catch` patterns;
    /// - closure parameters, capture-list names and `$`-prefixed names such as `$0`;
    /// - nested functions and their parameters;
    /// - `error` in a body with a `catch`, and `newValue` and `oldValue`.
    ///
    /// Swift's header lists the parameters but not the function's own name. A bound name read in the body refers to
    /// the binding rather than a member or a free function. The body is read in one pass.
    package static func boundNames(of entity: SourceEntity, language: SourceLanguage) -> Set<String> {
        var names = headerNames(of: entity, language: language)
        if language == .swift {
            names = SwiftBodyScan(entity.body, names: names).bound
        }
        return names
    }

    /// The members that a Swift callable in a type reads through implicit `self`, one per read in source order: each
    /// identifier that is not bound, not after `.`, `?.` or `\`, not a label, a declared or pattern name, or a
    /// type name (one with an uppercase first letter), and not in an attribute, a compiler directive or a type
    /// declared in the body. Empty for any other entity.
    static func reads(of entity: SourceEntity) -> [String] {
        guard isReader(entity) else { return [] }
        let scan = SwiftBodyScan(entity.body, names: headerNames(of: entity, language: .swift))
        return scan.shorthand + scan.candidates.filter { !scan.bound.contains($0) }
    }

    /// Whether the entity is a callable declared in a type, so that its body can read members through implicit
    /// `self`.
    static func isReader(_ entity: SourceEntity) -> Bool {
        guard !entity.resolvedContainerPath.isEmpty else { return false }
        switch entity.kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration: return true
        case .type, .typeExtension, .topLevelBinding: return false
        }
    }

    private static func headerNames(of entity: SourceEntity, language: SourceLanguage) -> Set<String> {
        if language == .swift {
            return Set(MemberReceiverBindings.parameterNames(of: entity))
        }
        let identifiers = (entity.declarationHeader ?? []).filter(MemberReferences.isIdentifier)
        return Set(identifiers + (entity.parameterNames ?? []))
    }
}

/// One pass over a Swift body that collects the names it binds and the identifiers that may read a member.
private struct SwiftBodyScan {
    /// `newValue` and `oldValue` name an accessor's values; the scan binds them in any body.
    private(set) var bound: Set<String> = ["newValue", "oldValue"]
    /// The identifiers that read a member unless they are bound, in source order.
    private(set) var candidates: [String] = []
    /// The name read by a shorthand binding, before the new local shadows it.
    private(set) var shorthand: [String] = []
    /// The text of the leaf before the one being visited, or empty after a skipped subtree.
    private var previous = ""

    init(_ body: SyntaxNode, names: Set<String>) {
        bound.formUnion(names)
        visit(body, parentKind: "", inPattern: false)
    }

    /// Subtrees that bind nothing in the body and read no member through its `self`: attributes, compiler
    /// directives and availability conditions, and types declared in the body, whose `self` is their own.
    private static let skippedKinds: Set<String> = [
        "attribute", "availability_condition", "directive", "diagnostic", "class_declaration", "protocol_declaration"
    ]

    /// The declarations whose `name` fields bind a name.
    private static let declaringKinds: Set<String> = [
        "parameter", "lambda_parameter", "capture_list_item", "function_declaration"
    ]

    /// The accessors whose identifier child, without a field, names their parameter: `set(value)`, `willSet(next)`
    /// and `didSet(old)`. Their bodies are in a `statements` child.
    private static let accessorKinds: Set<String> = ["computed_setter", "willset_clause", "didset_clause"]

    /// The leaves after which an identifier names a member of something else, or a statement label.
    private static let qualifiers: Set<String> = [".", "?.", "\\", "break", "continue"]
    private static let conditionalKinds: Set<String> = ["if_statement", "guard_statement", "while_statement"]

    private mutating func visit(_ node: SyntaxNode, parentKind: String, inPattern: Bool) {
        // Inside a body, a modifier such as `nonisolated(unsafe)` parses as a call.
        if Self.skippedKinds.contains(node.kind)
            || node.kind == "call_expression" && node.children.first?.text == "nonisolated"
        {
            previous = ""
            return
        }
        if node.kind == "catch_block" {
            bound.insert("error")
        }
        guard node.children.isEmpty else {
            let isPattern = inPattern || node.kind == "pattern"
            for (index, child) in node.children.enumerated() {
                if Self.conditionalKinds.contains(node.kind), child.fieldName == "bound_identifier" {
                    let rest = node.children.dropFirst(index + 1).prefix {
                        $0.text != "," && $0.text != "{" && $0.text != "else"
                    }
                    let name = MemberReferences.identifier(child.text)
                    if !rest.contains(where: { $0.text == "=" && !$0.isNamed }), !bound.contains(name),
                       Self.isMemberName(name)
                    {
                        shorthand.append(name)
                    }
                }
                visit(child, parentKind: node.kind, inPattern: isPattern)
            }
            return
        }
        if node.kind.hasSuffix("comment") {
            return
        }
        defer { previous = node.text }
        guard node.kind == "simple_identifier" else { return }
        let name = MemberReferences.identifier(node.text)
        let isQualified = Self.qualifiers.contains(previous)
        if isBinding(node, parentKind: parentKind, inPattern: inPattern) || name.hasPrefix("$") {
            // In a pattern such as `case .some(let v)`, the case name after the dot binds nothing.
            if !isQualified {
                bound.insert(name)
            }
            return
        }
        guard !isQualified, node.fieldName != "name", node.fieldName != "external_name",
              parentKind != "value_argument_label",
              parentKind != "navigation_suffix", Self.isMemberName(name)
        else { return }
        candidates.append(name)
    }

    private func isBinding(_ node: SyntaxNode, parentKind: String, inPattern: Bool) -> Bool {
        if inPattern || node.fieldName == "bound_identifier" || Self.accessorKinds.contains(parentKind) {
            return true
        }
        let isDeclaredName = node.fieldName == "name"
        return isDeclaredName && Self.declaringKinds.contains(parentKind)
    }

    /// Whether the identifier can name a member: not `_`, and not a type, whose name starts with an uppercase letter.
    private static func isMemberName(_ name: String) -> Bool {
        name != "_" && MemberReferences.isIdentifier(name) && name.first?.isUppercase == false
    }
}
