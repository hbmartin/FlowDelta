extension MemberTypeNames {
    private struct RustSizingContext {
        let module: RustModules.Module
        let scope: MemberScope
        let parameters: [String: RustApplicability]
        /// The bounds that say which trait declares an associated type a parameter names.
        var bounds: [RustSizingBound] = []
        /// Whether the parameters are the caller's own generics rather than a declaration's, which arguments fill.
        var rigid = false
    }

    /// Whether a type the caller writes is `Sized`, where `parameters` are the caller's own generics.
    func rustTypeSizing(
        _ spelling: String,
        in module: RustModules.Module,
        scope: MemberScope,
        parameters: [String: RustApplicability],
        bounds: [RustSizingBound] = []
    ) -> RustApplicability {
        var remaining = 128
        return rustTypeSizing(
            spelling,
            in: RustSizingContext(module: module, scope: scope, parameters: parameters, bounds: bounds, rigid: true),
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
        if let projection = Self.rustSizingProjection(spelling, isParameter: { context.parameters[$0] != nil }) {
            return rustProjectionSizing(projection, in: context, remaining: &remaining)
        }
        let segments = RustModules.pathSegments(spelling)
        guard let root = segments.first, let leaf = segments.last, !spelling.hasPrefix("<"),
              segments.allSatisfy({ MemberReferences.isIdentifier(RustModules.typeStem($0)) }),
              segments.count == 1 || root != "Self" && context.parameters[root] == nil
        else { return .uncertain }
        let local = segments.count == 1 && !spelling.hasPrefix("::")
            ? rustBlockSizingDeclarations(named: RustModules.typeStem(root), in: context.module, reader: context.scope)
            : []
        let owners = local.isEmpty ? rustQualifiedOwners(spelling, in: context.module, scope: context.scope) : []
        if local.isEmpty, owners.isEmpty {
            return rustStandardNominalIsSized(segments, absolute: spelling.hasPrefix("::"), in: context)
                ? .applies : .uncertain
        }
        let declarations = local.isEmpty ? owners.compactMap {
            rustSizingDeclaration(of: Self.nominalRustOwner($0), reader: context.scope)
        } : local
        guard declarations.count == 1, owners.count <= 1, let declaration = declarations.first,
              let sizing = declaration.sizing
        else { return .uncertain }
        switch sizing {
        case .sized:
            return .applies
        case let .tail(tail, parameters, bounds):
            let arguments = Self.rustArguments(in: leaf).filter { !Self.isRustLifetime($0) }
            let declared = bounds.map { bound in
                RustSizingBound(
                    subject: Self.rustNormalized(bound.subject),
                    bound: bound.bound,
                    module: declaration.module,
                    scope: declaration.scope
                )
            }
            return rustTailSizing(
                tail,
                parameters: parameters,
                arguments: arguments,
                declaration: declaration,
                bounds: declared,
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
        declaration: RustSizingDeclaration,
        bounds: [RustSizingBound],
        in context: RustSizingContext,
        remaining: inout Int
    ) -> RustApplicability {
        guard arguments.count <= parameters.count else { return .uncertain }
        let module = declaration.module
        let scope = declaration.scope
        var sizing: [String: RustApplicability] = [:]
        for (index, parameter) in parameters.enumerated() {
            guard let name = parameter.name else { continue }
            guard sizing[name] == nil else { return .uncertain }
            if arguments.indices.contains(index) {
                sizing[name] = rustTypeSizing(arguments[index], in: context, remaining: &remaining)
            } else if let defaultType = parameter.defaultType {
                let earlier = RustSizingContext(module: module, scope: scope, parameters: sizing, bounds: bounds)
                sizing[name] = rustTypeSizing(defaultType, in: earlier, remaining: &remaining)
            } else {
                sizing[name] = .uncertain
            }
        }
        let declaration = RustSizingContext(module: module, scope: scope, parameters: sizing, bounds: bounds)
        return rustTypeSizing(tail, in: declaration, remaining: &remaining)
    }

    /// An associated type is `Sized` unless the trait that declares it relaxes it, and a binding such as
    /// `Deref<Target = str>` names its type. `P::Name` finds that trait among the bounds on `P`. Only a caller's own
    /// generic is known to leave a relaxed one unsized; an argument may still fill it with a sized type.
    private func rustProjectionSizing(
        _ projection: RustSizingProjection, in context: RustSizingContext, remaining: inout Int
    ) -> RustApplicability {
        let bounds = context.bounds.filter { $0.subject == projection.base }.map { bound in
            let origins = rustTraitOrigins(Self.rustBoundTrait(bound.bound), in: bound.module, scope: bound.scope)
            return (written: bound.bound, origins: origins)
        }
        let origins = projection.trait.map { [rustTraitOrigins($0, in: context.module, scope: context.scope)] }
            ?? bounds.map(\.origins).filter { rustAssociatedTypeIsSized(projection.member, of: $0) != nil }
        guard let trait = origins.first, Set(origins).count == 1,
              let isSized = rustAssociatedTypeIsSized(projection.member, of: trait)
        else { return .uncertain }
        if isSized {
            return .applies
        }
        let bindings = Set(bounds.filter { $0.origins == trait }.compactMap {
            Self.rustAssociatedBinding(projection.member, in: $0.written)
        })
        if let binding = bindings.first, bindings.count == 1 {
            return rustTypeSizing(binding, in: context, remaining: &remaining)
        }
        return context.rigid && context.parameters[projection.base] != nil ? .different : .uncertain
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
