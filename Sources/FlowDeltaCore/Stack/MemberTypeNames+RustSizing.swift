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
        if let argument = rustStandardCellArgument(spelling, in: context) {
            // A standard cell or lock stores its argument inline, so it has the argument's size.
            return rustTypeSizing(argument, in: context, remaining: &remaining)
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
        let arguments = Self.rustArguments(in: leaf).filter { !$0.hasPrefix("'") }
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
