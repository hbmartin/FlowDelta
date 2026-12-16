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
        if let argument = rustStandardCellArgument(spelling, in: context) {
            // A standard cell or lock stores its argument inline, so it has the argument's size.
            return rustTypeSizing(argument, in: context, remaining: &remaining)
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

    /// Whether the associated type a projection names is `Sized`, where `parameters` are the caller's own generics.
    func rustProjectionSizing(
        _ projection: RustSizingProjection,
        in module: RustModules.Module,
        scope: MemberScope,
        parameters: [String: RustApplicability],
        bounds: [RustSizingBound]
    ) -> RustApplicability {
        var remaining = 128
        let context = RustSizingContext(
            module: module, scope: scope, parameters: parameters, bounds: bounds, rigid: true
        )
        return rustProjectionSizing(projection, in: context, remaining: &remaining)
    }

    /// An associated type is `Sized` unless the trait that declares it relaxes it. A binding such as
    /// `Deref<Target = str>` names its type, and a constraint such as `Walk<Stride: Copy>` proves it `Sized`, but
    /// only for the trait's own arguments: a bound on other arguments, which may yet name the same types, leaves
    /// the size unknown. `P::Name` finds that trait among the bounds on `P`. Only a caller's own generic is known to
    /// leave a relaxed one unsized; an argument may still fill it with a sized type.
    private func rustProjectionSizing(
        _ projection: RustSizingProjection, in context: RustSizingContext, remaining: inout Int
    ) -> RustApplicability {
        guard let trait = rustProjectionTrait(
            projection, in: context.module, scope: context.scope, bounds: context.bounds
        ), let isSized = rustAssociatedTypeIsSized(projection.member, of: trait.origins)
        else { return .uncertain }
        if isSized {
            return .applies
        }
        var bindings: Set<String> = []
        for bound in context.bounds where bound.subject == projection.base {
            let binding = Self.rustAssociatedBinding(projection.member, in: bound.bound)
            let constraint = Self.rustAssociatedConstraint(projection.member, in: bound.bound)
            guard binding != nil || constraint != nil else { continue }
            let instance = rustTraitInstance(of: bound)
            guard instance.origins == trait.origins else { continue }
            guard instance.arguments == trait.arguments else { return .uncertain }
            if let constraint, rustConstraintProvesSized(constraint, in: bound) {
                return .applies
            }
            if let binding {
                bindings.insert(binding)
            }
        }
        if let binding = bindings.first, bindings.count == 1 {
            return rustTypeSizing(binding, in: context, remaining: &remaining)
        }
        return context.rigid && context.parameters[projection.base] != nil ? .different : .uncertain
    }

    /// Whether a constraint's bounds, such as `Copy` in `Walk<Stride: Copy>`, prove its associated type `Sized`:
    /// `Sized` does, and so does a standard trait that has it as a supertrait.
    private func rustConstraintProvesSized(_ constraint: [String], in bound: RustSizingBound) -> Bool {
        constraint.contains { item in
            let origins = rustTraitOrigins(Self.rustBoundTrait(item), in: bound.module, scope: bound.scope)
            guard origins.count == 1, case let .standard(path) = origins.first, let name = path.first,
                  path.count == 1
            else { return false }
            return RustModules.sizedTraits.contains(name)
        }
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
        rustStandardPath(segments, absolute: absolute, in: context).map(Self.rustSizedStandardTypes.contains) == true
    }

    /// The path in `std`, `core` or `alloc` of the type a path names, or the name of a builtin prelude type.
    private func rustStandardPath(_ segments: [String], absolute: Bool, in context: RustSizingContext) -> String? {
        guard segments.allSatisfy({ MemberReferences.isIdentifier(RustModules.typeStem($0)) }) else { return nil }
        let spelling = (absolute ? "::" : "") + segments.map(RustModules.typeStem).joined(separator: "::")
        guard case let .external(path, absolute) = rustLexicalTypeName(
            spelling, in: context.module, scope: context.scope
        ), let root = path.first, path.count > 1 ? Self.standardRustCrates.contains(root) : !absolute
        else { return nil }
        return path.joined(separator: "::")
    }

    /// The type argument of a standard cell or lock, such as `T` in `Mutex<T>`.
    private func rustStandardCellArgument(_ spelling: String, in context: RustSizingContext) -> String? {
        let segments = RustModules.pathSegments(spelling)
        guard let leaf = segments.last,
              let path = rustStandardPath(segments, absolute: spelling.hasPrefix("::"), in: context),
              Self.rustStandardCells.contains(path)
        else { return nil }
        let arguments = Self.rustArguments(in: leaf).filter { !Self.isRustLifetime($0) }
        return arguments.count == 1 ? arguments.first : nil
    }

    /// References, pointers and function pointers are sized, and so is each primitive type but `str`, unless a type
    /// in scope takes the primitive's name.
    private func rustPrimitiveSizing(_ spelling: String, in context: RustSizingContext) -> RustApplicability? {
        if !RustModules.receiverIndirections(spelling).isEmpty || Self.rustIsFunctionPointer(spelling) {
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

    /// Whether a normalized spelling is a function pointer type, such as `fn(u8)->u8`, `unsafe extern"C"fn()` or
    /// `for<'a>fn(&'a u8)`.
    private static func rustIsFunctionPointer(_ spelling: String) -> Bool {
        let syntax = RustTypeSpelling(spelling)
        guard let keyword = syntax.topLevelWord("fn"), syntax.matches("(", at: keyword.upperBound) else { return false }
        var qualifiers = syntax.trimmed(0 ..< keyword.lowerBound)
        if qualifiers.hasPrefix("for<") {
            // A higher-ranked binder ends at the first top-level offset after its opening bracket.
            let binder = RustTypeSpelling(qualifiers)
            let end = binder.topLevelOffsets().first { $0 > 3 } ?? binder.count
            guard binder.matches(">", at: end - 1) else { return false }
            qualifiers = binder.trimmed(end ..< binder.count)
        }
        var words = qualifiers.split(separator: " ")[...]
        if words.first == "unsafe" {
            words = words.dropFirst()
        }
        if let abi = words.first, abi.hasPrefix("extern") {
            let name = abi.dropFirst("extern".count)
            guard name.isEmpty || name.count > 1 && name.first == "\"" && name.last == "\"" else { return false }
            words = words.dropFirst()
        }
        return words.isEmpty
    }

    private static let rustSizedPrimitives: Set<String> = [
        "()", "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize"
    ]

    /// Standard types that are sized whatever their arguments, by their paths, and the builtin prelude's by name.
    /// Unsized ones such as `Path`, `OsStr` and `CStr` are absent, and so are the cells and locks, which have their
    /// argument's size.
    private static let rustSizedStandardTypes = Set([
        "String", "Vec", "Box", "Option", "Result",
        "std::string::String", "alloc::string::String", "std::vec::Vec", "alloc::vec::Vec",
        "std::boxed::Box", "alloc::boxed::Box", "std::option::Option", "core::option::Option",
        "std::result::Result", "core::result::Result",
        "std::marker::PhantomData", "core::marker::PhantomData",
        "std::collections::HashMap", "std::collections::hash_map::HashMap",
        "std::collections::HashSet", "std::collections::hash_set::HashSet",
        "std::rc::Rc", "alloc::rc::Rc", "std::rc::Weak", "alloc::rc::Weak",
        "std::sync::Arc", "alloc::sync::Arc", "std::sync::Weak", "alloc::sync::Weak",
        "std::time::Duration", "core::time::Duration",
        "std::cmp::Ordering", "core::cmp::Ordering", "std::sync::atomic::Ordering", "core::sync::atomic::Ordering"
    ]).union(["std", "alloc"].flatMap { crate in
        [
            "BTreeMap": "btree_map", "BTreeSet": "btree_set", "VecDeque": "vec_deque",
            "BinaryHeap": "binary_heap", "LinkedList": "linked_list"
        ].flatMap { name, module in
            ["\(crate)::collections::\(name)", "\(crate)::collections::\(module)::\(name)"]
        }
    })

    private static let rustStandardCells: Set<String> = [
        "std::cell::Cell", "core::cell::Cell", "std::cell::RefCell", "core::cell::RefCell",
        "std::sync::Mutex", "std::sync::RwLock"
    ]
}
