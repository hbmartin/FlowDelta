extension MemberReader {
    /// The members that Rust paths read through a type: `name` in `Type::name`, `crate::m::Type::name` or
    /// `Self::name`, at the offset of `name`, with the receiver its type gives. A lowercase segment before `name` is
    /// a module, and a path that continues past `name` names a nested item, so neither reads a member.
    func rustPathReads(
        in tokens: [SyntaxNode], context: Context
    ) -> [(offset: Int, member: String, receiver: MemberReceiver)] {
        var reads: [(offset: Int, member: String, receiver: MemberReceiver)] = []
        for index in tokens.indices.dropFirst(2) where tokens[index - 1].text == "::" {
            let token = tokens[index]
            let member = MemberReferences.identifier(token.text)
            let owner = tokens[index - 2]
            guard token.isNamed, MemberReferences.isIdentifier(member),
                  owner.text == "Self" || owner.text.first?.isUppercase == true,
                  index + 1 >= tokens.count || tokens[index + 1].text != "::"
            else { continue }
            let receiver = owner.text == "Self"
                ? context.selfReceiver(at: owner.range.start.utf16Offset) ?? .opaque
                : receiver(at: index - 2, in: tokens, context: context)
            reads.append((token.range.start.utf16Offset, member, receiver))
        }
        return reads
    }
}

extension MemberReader {
    struct RustAssociatedCall: Sendable {
        let name: String
        let owner: String
        let offset: Int
    }

    package static func rustOwner(of function: SyntaxNode) -> SyntaxNode? {
        let callee = function.kind == "generic_function"
            ? function.firstChild(fieldName: "function") ?? function : function
        guard callee.kind == "scoped_identifier" else { return nil }
        return callee.firstChild(fieldName: "path")
    }

    /// Macro arguments have token trees where a parsed call would name its owner.
    static func rustTokenOwner(endingAt end: Int, in tokens: [SyntaxNode]) -> String? {
        guard tokens[end].isNamed, MemberReferences.isIdentifier(RustModules.identifier(tokens[end].text))
        else { return nil }
        var start = end
        while start >= 2, tokens[start - 1].text == "::", tokens[start - 2].isNamed,
              MemberReferences.isIdentifier(RustModules.identifier(tokens[start - 2].text))
        {
            start -= 2
        }
        if start > 0, tokens[start - 1].text == "::" {
            guard start < 2 || tokens[start - 2].text != ">" else { return nil }
            start -= 1
        }
        return tokens[start ... end].map(\.text).joined()
    }

    struct RustExpressionSites {
        var calls: [Int: RustAssociatedCall] = [:]
        var references: [Int: SyntaxNode] = [:]
    }

    static func rustExpressionSites(in body: SyntaxNode) -> RustExpressionSites {
        var pending = [body]
        var sites = RustExpressionSites()
        while let node = pending.popLast() {
            if node.kind == "call_expression", let function = node.firstChild(fieldName: "function"),
               let owner = rustOwner(of: function)
            {
                let callee = function.kind == "generic_function"
                    ? function.firstChild(fieldName: "function") ?? function : function
                if let name = callee.firstChild(fieldName: "name") {
                    sites.calls[node.range.end.utf16Offset] = RustAssociatedCall(
                        name: name.text, owner: owner.text, offset: name.range.start.utf16Offset
                    )
                }
            }
            if node.kind == "field_expression", let value = node.firstChild(fieldName: "value"),
               ["parenthesized_expression", "reference_expression"].contains(value.kind),
               let field = node.firstChild(fieldName: "field")
            {
                sites.references[field.range.start.utf16Offset] = value
            }
            pending.append(contentsOf: node.children)
        }
        return sites
    }

    func rustAssociatedCallResult(_ call: RustAssociatedCall, context: Context) -> MemberReceiver {
        if let declared = typeNames.rustResult(
            of: call.name, through: call.owner, in: context.rustModule, file: context.path, at: call.offset
        ) {
            return declared.map(MemberReceiver.rustResult) ?? .opaque
        }
        guard Self.isRustConstructorName(call.name) else { return .opaque }
        return call.owner == "Self"
            ? context.selfReceiver(at: call.offset) ?? .opaque : .type(call.owner)
    }

    func rustReferenceReceiver(_ node: SyntaxNode, context: Context) -> MemberReceiver? {
        var value = node
        var borrowed: [String] = []
        while true {
            if value.kind == "parenthesized_expression",
               let child = value.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
            {
                value = child
            } else if value.kind == "reference_expression", let child = value.firstChild(fieldName: "value") {
                borrowed.append(value.children.contains { $0.kind == "mutable_specifier" } ? "&mut" : "&")
                value = child
            } else {
                break
            }
        }
        let receiver: MemberReceiver
        if value.kind == "identifier" || value.kind == "self" {
            receiver = namedReceiver(value.text, at: value.range.start.utf16Offset, context: context)
        } else if let call = context.rustCalls[value.range.end.utf16Offset], value.kind == "call_expression" {
            receiver = rustAssociatedCallResult(call, context: context)
        } else {
            return nil
        }
        if borrowed.isEmpty {
            return receiver
        }
        switch receiver {
        case let .type(name):
            return .type(borrowed.map { $0 == "&" ? $0 : $0 + " " }.joined() + name)
        case var .rustResult(result):
            result.borrowedIndirections.insert(contentsOf: borrowed, at: 0)
            return .rustResult(result)
        default:
            return .opaque
        }
    }

    /// Whether a Rust associated function's name says it builds its own type, by convention.
    static func isRustConstructorName(_ name: String) -> Bool {
        name == "new" || name == "default" || name.hasPrefix("with_") || name.hasPrefix("from")
            || name.hasPrefix("new_")
    }
}
