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
    /// `Self` is the owner. A lowercase owner is a module, whose functions' results the analyzed files declare; `path`
    /// is the owner's whole path when it starts with `crate`, `self` or `super`, such as `crate::util` for
    /// `crate::util::make()`, which names its module exactly.
    func rustAssociatedCallResult(
        _ callee: String, owner: SyntaxNode, path: String, context: Context
    ) -> MemberReceiver {
        let ownerType: MemberReceiver? = if owner.text == "Self" {
            context.selfReceiver(at: owner.range.start.utf16Offset)
        } else if owner.text.first?.isUppercase == true, MemberReferences.isIdentifier(owner.text) {
            .type(owner.text)
        } else {
            nil
        }
        let origin = owner.text == "Self" ? context.selfType ?? owner.text : path
        if let declared = typeNames.rustResult(of: callee, through: origin, in: context.rustModule) {
            guard let declared else { return .opaque }
            return declared == "Self" ? ownerType ?? .opaque : .type(declared)
        }
        return Self.isRustConstructorName(callee) ? ownerType ?? .opaque : .opaque
    }

    /// The path that ends at the owner token of an associated call: from its first segment when that is `crate`,
    /// `self` or `super`, such as `super::super` or `crate::util`, and otherwise the owner token alone.
    static func rustOwnerPath(endingAt owner: Int, in tokens: [SyntaxNode]) -> String {
        var start = owner
        while start >= 2, tokens[start - 1].text == "::", tokens[start - 2].isNamed {
            start -= 2
        }
        guard ["crate", "self", "super"].contains(tokens[start].text) else { return tokens[owner].text }
        return tokens[start ... owner].map(\.text).joined()
    }

    /// Whether a Rust associated function's name says it builds its own type, by convention.
    static func isRustConstructorName(_ name: String) -> Bool {
        name == "new" || name == "default" || name.hasPrefix("with_") || name.hasPrefix("from")
            || name.hasPrefix("new_")
    }
}
