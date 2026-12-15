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
        if let primitive = rustPrimitiveSizing(spelling, in: context) {
            return primitive
        }
        if spelling.hasPrefix("dyn ") {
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
            let arguments = Self.rustArguments(in: leaf).filter { !$0.hasPrefix("'") }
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

    private func rustTailSizing(
        _ tail: String,
        parameters: [String?],
        arguments: [String],
        owner: RustModules.Module,
        scope: MemberScope,
        in context: RustSizingContext,
        remaining: inout Int
    ) -> RustApplicability {
        guard arguments.count <= parameters.count else { return .uncertain }
        var sizing: [String: RustApplicability] = [:]
        for (index, parameter) in parameters.enumerated() {
            guard let parameter else { continue }
            guard sizing[parameter] == nil else { return .uncertain }
            sizing[parameter] = arguments.indices.contains(index)
                ? rustTypeSizing(arguments[index], in: context, remaining: &remaining) : .uncertain
        }
        let declaration = RustSizingContext(
            module: .init(crate: owner.crate, path: Array(owner.path.dropLast())),
            scope: scope,
            parameters: sizing
        )
        return rustTypeSizing(tail, in: declaration, remaining: &remaining)
    }

    private func rustStandardNominalIsSized(
        _ segments: [String], absolute: Bool, in context: RustSizingContext
    ) -> Bool {
        let path = segments.map(RustModules.typeStem).joined(separator: "::")
        let spelling = (absolute ? "::" : "") + path
        guard case let .external(expanded, absolute) = rustLexicalTypeName(
            spelling, in: context.module, scope: context.scope
        ), let leaf = expanded.last else { return false }
        if expanded.count == 1 {
            return !absolute && Self.standardRustTypes[leaf] != nil
        }
        return Self.standardRustTypes[leaf, default: []].contains(expanded.joined(separator: "::"))
    }

    /// References and pointers are sized, and so is each primitive type but `str`, unless a type in scope takes
    /// the primitive's name.
    private func rustPrimitiveSizing(_ spelling: String, in context: RustSizingContext) -> RustApplicability? {
        if !RustModules.receiverIndirections(spelling).isEmpty {
            return .applies
        }
        let sized = Self.rustSizedPrimitives.contains(spelling)
        guard sized || spelling == "str", !rustPrimitiveIsShadowed(spelling, in: context) else { return nil }
        return sized ? .applies : .different
    }

    /// Whether a primitive's name binds to a type instead: one that a declaration, an import or a glob brings into
    /// scope, or whatever an import from an unanalyzed crate names. A module of that name, such as `std::str` or a
    /// local `mod u8`, leaves the primitive type as it is, as does an import from `std::primitive`.
    private func rustPrimitiveIsShadowed(_ name: String, in context: RustSizingContext) -> Bool {
        guard MemberReferences.isIdentifier(name) else { return false }
        let owners = rustQualifiedOwners(name, in: context.module, scope: context.scope).map(Self.nominalRustOwner)
        if !owners.isEmpty {
            return owners.contains { rustTypes[$0] != nil || rustIndex?.typePaths.contains($0) == true }
        }
        let scope = context.scope
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        return visibleRustTypeImports(lookup, in: context.module).contains { binding in
            guard binding.local == name, let root = binding.path.first else { return false }
            let standard = Self.standardRustCrates.contains(root)
            return !(standard && [[root, name], [root, "primitive", name]].contains(binding.path))
        }
    }

    private static let rustSizedPrimitives: Set<String> = [
        "()", "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize"
    ]
}
