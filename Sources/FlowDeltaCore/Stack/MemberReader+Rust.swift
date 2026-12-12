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
    /// The type of a Rust associated call `Owner::callee(…)`: the owner's own type for a constructor by convention
    /// (`new`, `default`, `with_…` or `from…`), or the result that the analyzed files declare for `callee`, where
    /// `Self` is the owner. A lowercase owner is a module, whose functions' results the analyzed files declare.
    func rustAssociatedCallResult(_ callee: String, owner: SyntaxNode, context: Context) -> MemberReceiver {
        let ownerType: MemberReceiver? = if owner.text == "Self" {
            context.selfReceiver(at: owner.range.start.utf16Offset)
        } else if owner.text.first?.isUppercase == true, MemberReferences.isIdentifier(owner.text) {
            .type(owner.text)
        } else {
            nil
        }
        if let ownerType, Self.isRustConstructorName(callee) {
            return ownerType
        }
        guard let result = typeNames.result(of: callee, family: .rust) else { return .opaque }
        return result == "Self" ? ownerType ?? .opaque : .type(result)
    }

    /// Whether a Rust associated function's name says it builds its own type, by convention.
    static func isRustConstructorName(_ name: String) -> Bool {
        name == "new" || name == "default" || name.hasPrefix("with_") || name.hasPrefix("from")
            || name.hasPrefix("new_")
    }
}
