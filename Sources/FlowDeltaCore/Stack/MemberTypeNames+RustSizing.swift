extension MemberTypeNames {
    private struct RustSizingContext {
        let module: RustModules.Module
        let scope: MemberScope
        let parameters: [String: RustApplicability]
    }

    func rustTypeSizing(
        _ spelling: String,
        in module: RustModules.Module,
        scope: MemberScope,
        parameters: [String: RustApplicability]
    ) -> RustApplicability {
        var remaining = 128
        return rustTypeSizing(
            spelling,
            in: RustSizingContext(module: module, scope: scope, parameters: parameters),
            remaining: &remaining
        )
    }

    private func rustTypeSizing(
        _ spelling: String, in context: RustSizingContext, remaining: inout Int
    ) -> RustApplicability {
        guard remaining > 0 else { return .uncertain }
        remaining -= 1
        let spelling = Self.rustNormalized(spelling)
        if let parameter = context.parameters[spelling] {
            return parameter
        }
        if !RustModules.receiverIndirections(spelling).isEmpty || Self.rustSizedPrimitives.contains(spelling) {
            return .applies
        }
        if spelling == "str" || spelling.hasPrefix("dyn ") {
            return .different
        }
        if let open = spelling.first, open == "(" || open == "[", RustTypeSpelling(spelling).topLevelOffsets() == [0] {
            let inner = String(spelling.dropFirst().dropLast())
            if open == "[" {
                // A fixed array has a sized element in well-formed Rust. A slice is dynamically sized.
                return Self.rustTypeList(inner, separator: ";").count == 2 ? .applies : .different
            }
            guard let tail = Self.rustTypeList(inner, separator: ",").last else { return .uncertain }
            // A parenthesized type has its underlying size. A tuple has the size of its last element.
            return rustTypeSizing(tail, in: context, remaining: &remaining)
        }
        return rustNominalSizing(spelling, in: context, remaining: &remaining)
    }

    private func rustNominalSizing(
        _ spelling: String, in context: RustSizingContext, remaining: inout Int
    ) -> RustApplicability {
        let segments = RustModules.pathSegments(spelling)
        guard let root = segments.first, let leaf = segments.last, !spelling.hasPrefix("<"),
              segments.allSatisfy({ MemberReferences.isIdentifier(RustModules.typeStem($0)) }),
              segments.count == 1 || root != "Self" && context.parameters[root] == nil
        else { return .uncertain }
        let owners = rustQualifiedOwners(spelling, in: context.module, scope: context.scope)
        if owners.isEmpty {
            return rustStandardNominalIsSized(segments, absolute: spelling.hasPrefix("::"), in: context)
                ? .applies : .uncertain
        }
        guard owners.count == 1, let owner = owners.first,
              let declarations = rustTypes[Self.nominalRustOwner(owner)], declarations.count == 1,
              let declaration = declarations.first, let sizing = declaration.sizing
        else { return .uncertain }
        switch sizing {
        case .sized:
            return .applies
        case let .tail(tail, parameters):
            let arguments = Self.rustArguments(in: leaf).filter { !Self.isRustLifetime($0) }
            return rustTailSizing(
                tail,
                parameters: parameters,
                arguments: arguments,
                owner: owner,
                scope: declaration.scope,
                in: context,
                remaining: &remaining
            )
        }
    }

    /// The size of a declaration's tail once its arguments fill its parameters. An omitted argument takes its
    /// parameter's default, which is sized where the declaration is, after the parameters before it.
    private func rustTailSizing(
        _ tail: String,
        parameters: [RustModules.SizingParameter],
        arguments: [String],
        owner: RustModules.Module,
        scope: MemberScope,
        in context: RustSizingContext,
        remaining: inout Int
    ) -> RustApplicability {
        guard arguments.count <= parameters.count else { return .uncertain }
        let module = RustModules.Module(crate: owner.crate, path: Array(owner.path.dropLast()))
        var sizing: [String: RustApplicability] = [:]
        for (index, parameter) in parameters.enumerated() {
            guard let name = parameter.name else { continue }
            guard sizing[name] == nil else { return .uncertain }
            if arguments.indices.contains(index) {
                sizing[name] = rustTypeSizing(arguments[index], in: context, remaining: &remaining)
            } else if let defaultType = parameter.defaultType {
                let earlier = RustSizingContext(module: module, scope: scope, parameters: sizing)
                sizing[name] = rustTypeSizing(defaultType, in: earlier, remaining: &remaining)
            } else {
                sizing[name] = .uncertain
            }
        }
        let declaration = RustSizingContext(module: module, scope: scope, parameters: sizing)
        return rustTypeSizing(tail, in: declaration, remaining: &remaining)
    }

    /// Whether a generic argument is a lifetime, a quote before a name, rather than a char literal such as `'x'`.
    private static func isRustLifetime(_ argument: String) -> Bool {
        guard argument.first == "'" else { return false }
        let name = argument.dropFirst()
        return !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "#" }
    }

    private func rustStandardNominalIsSized(
        _ segments: [String], absolute: Bool, in context: RustSizingContext
    ) -> Bool {
        let path = segments.map(RustModules.typeStem).joined(separator: "::")
        let spelling = (absolute ? "::" : "") + path
        switch rustLexicalTypeName(spelling, in: context.module, scope: context.scope) {
        case let .external(expanded, absolute):
            guard let root = expanded.first, let leaf = expanded.last,
                  absolute || !hasRustLocalOwner(root, in: context.module)
            else { return false }
            return Self.standardRustTypes[leaf, default: []].contains(expanded.joined(separator: "::"))
        case let .lexical(_, _, _, globs):
            return globs.isEmpty && Self.standardRustTypes[path] != nil
        default:
            return false
        }
    }

    private static let rustSizedPrimitives: Set<String> = [
        "()", "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize"
    ]
}
