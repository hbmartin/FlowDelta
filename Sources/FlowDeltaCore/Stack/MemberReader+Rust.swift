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
            .type(path)
        } else {
            nil
        }
        let origin = owner.text == "Self" ? context.selfType ?? owner.text : path
        if let declared = typeNames.rustResult(
            of: callee, through: origin, in: context.rustModule, file: context.path, at: owner.range.start.utf16Offset
        ) {
            guard let declared else { return .opaque }
            return .rustResult(declared)
        }
        return Self.isRustConstructorName(callee) ? ownerType ?? .opaque : .opaque
    }

    /// The qualified path ending at the owner token, absolute when `::` starts it. A turbofish between segments, as
    /// in `Outer::<T>::Inner`, is part of the path; a qualified-self prefix, as in `<Cart as Shop>::Item`, is not, and
    /// the path after it is relative.
    static func rustOwnerPath(endingAt owner: Int, in tokens: [SyntaxNode]) -> String {
        var start = owner
        while true {
            while start >= 2, tokens[start - 1].text == "::", tokens[start - 2].isNamed {
                start -= 2
            }
            guard start >= 2, tokens[start - 1].text == "::",
                  let open = rustAngleOpening(closedAt: start - 2, in: tokens)
            else { break }
            guard open >= 2, tokens[open - 1].text == "::", tokens[open - 2].isNamed else {
                return tokens[start ... owner].map(\.text).joined()
            }
            start = open - 2
        }
        let absolute = start > 0 && tokens[start - 1].text == "::"
        return (absolute ? "::" : "") + tokens[start ... owner].map(\.text).joined()
    }

    /// The `<` that the `>` at `close` closes, when the token there is one and no `;`, `{` or `}` comes between them.
    private static func rustAngleOpening(closedAt close: Int, in tokens: [SyntaxNode]) -> Int? {
        guard tokens[close].text == ">", !tokens[close].isNamed else { return nil }
        var depth = 0
        for index in stride(from: close, through: 0, by: -1) where !tokens[index].isNamed {
            switch tokens[index].text {
            case ">":
                depth += 1
            case "<":
                depth -= 1
                if depth == 0 {
                    return index
                }
            case ";", "{", "}":
                return nil
            default:
                break
            }
        }
        return nil
    }

    /// Whether a Rust associated function's name says it builds its own type, by convention.
    static func isRustConstructorName(_ name: String) -> Bool {
        name == "new" || name == "default" || name.hasPrefix("with_") || name.hasPrefix("from")
            || name.hasPrefix("new_")
    }
}
