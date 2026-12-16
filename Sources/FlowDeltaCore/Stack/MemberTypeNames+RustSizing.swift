extension MemberTypeNames {
    private struct RustSizingContext {
        let module: RustModules.Module
        let scope: MemberScope
        let parameters: [String: RustApplicability]
        /// The bounds that say which trait declares an associated type a parameter names.
        var bounds: [RustSizingBound] = []
        /// Whether the parameters are the caller's own generics rather than a declaration's, which arguments fill.
        var rigid = false
        /// The item that declares the parameters.
        var binder: RustBinder?

        /// Where the context's types are written, with its parameters as their generics.
        var site: RustTypeSite {
            RustTypeSite(module: module, scope: scope, parameters: Set(parameters.keys), binder: binder)
        }

        /// The caller's context at a site, whose parameters are its own generics.
        init(caller site: RustTypeSite, parameters: [String: RustApplicability], bounds: [RustSizingBound]) {
            self.init(module: site.module, scope: site.scope, parameters: parameters, bounds: bounds, rigid: true)
            binder = site.binder
        }

        /// The context of a type written at `site`, such as the type a bound binds: the site's module and scope, with
        /// the parameters the site has in scope. A parameter of the context's own item keeps its size, and any other
        /// has an unknown size, so a method's generic does not hide the type its impl's header names.
        func reading(at site: RustTypeSite) -> RustSizingContext {
            let same = site.binder == binder
            var context = RustSizingContext(
                module: site.module,
                scope: site.scope,
                parameters: Dictionary(uniqueKeysWithValues: site.parameters.map { name in
                    (name, same ? parameters[name] ?? .uncertain : .uncertain)
                }),
                bounds: bounds,
                rigid: rigid && same
            )
            context.binder = site.binder
            return context
        }

        init(
            module: RustModules.Module,
            scope: MemberScope,
            parameters: [String: RustApplicability],
            bounds: [RustSizingBound] = [],
            rigid: Bool = false
        ) {
            self.module = module
            self.scope = scope
            self.parameters = parameters
            self.bounds = bounds
            self.rigid = rigid
        }
    }

    /// Whether a type the caller writes at `site` is `Sized`, where `parameters` are the caller's own generics.
    func rustTypeSizing(
        _ spelling: String, at site: RustTypeSite, parameters: [String: RustApplicability], bounds: [RustSizingBound]
    ) -> RustApplicability {
        var remaining = 128
        return rustTypeSizing(
            spelling,
            in: RustSizingContext(caller: site, parameters: parameters, bounds: bounds),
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
        let absolute = spelling.hasPrefix("::")
        // A path rooted in `Self` or a generic names no item, but `::std::vec::Vec` is absolute whatever generic is
        // named `std`.
        guard let root = segments.first, let leaf = segments.last, !spelling.hasPrefix("<"),
              segments.allSatisfy({ MemberReferences.isIdentifier(RustModules.typeStem($0)) }),
              segments.count == 1 || absolute || root != "Self" && context.parameters[root] == nil
        else { return .uncertain }
        let local = Self.rustBareTypeName(spelling).flatMap {
            rustBlockSizingDeclarations(named: $0, in: context.module, reader: context.scope)
        }
        let owners = local == nil ? rustQualifiedOwners(spelling, in: context.module, scope: context.scope) : []
        if local?.isEmpty ?? owners.isEmpty {
            return rustStandardNominalSizing(segments, absolute: absolute, in: context)
        }
        let declarations = local ?? owners.compactMap {
            rustSizingDeclaration(of: Self.nominalRustOwner($0), reader: context.scope)
        }
        guard declarations.count == 1, owners.count <= 1, let declaration = declarations.first,
              let sizing = declaration.sizing
        else { return .uncertain }
        switch sizing {
        case .sized:
            return .applies
        case let .tail(tail, parameters, bounds):
            let arguments = Self.rustArguments(in: leaf).filter { !Self.isRustLifetime($0) }
            let site = RustTypeSite(
                module: declaration.module,
                scope: declaration.scope,
                parameters: Set(parameters.compactMap(\.name)),
                binder: RustBinder(declaration.scope)
            )
            let declared = bounds.map { bound in
                RustSizingBound(subject: Self.rustNormalized(bound.subject), bound: bound.bound, site: site)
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
                var earlier = RustSizingContext(module: module, scope: scope, parameters: sizing, bounds: bounds)
                earlier.binder = RustBinder(scope)
                sizing[name] = rustTypeSizing(defaultType, in: earlier, remaining: &remaining)
            } else {
                sizing[name] = .uncertain
            }
        }
        var declaration = RustSizingContext(module: module, scope: scope, parameters: sizing, bounds: bounds)
        declaration.binder = RustBinder(scope)
        return rustTypeSizing(tail, in: declaration, remaining: &remaining)
    }

    /// Whether the associated type a projection names is `Sized`, where `parameters` are the caller's own generics,
    /// which the caller writes at `site`.
    func rustProjectionSizing(
        _ projection: RustSizingProjection,
        at site: RustTypeSite,
        parameters: [String: RustApplicability],
        bounds: [RustSizingBound]
    ) -> RustApplicability {
        var remaining = 128
        let context = RustSizingContext(caller: site, parameters: parameters, bounds: bounds)
        return rustProjectionSizing(projection, in: context, remaining: &remaining)
    }

    /// An associated type is `Sized` unless the trait that declares it relaxes it. A binding such as
    /// `Deref<Target = str>` names its type where the bound is written, and a constraint such as `Walk<Stride: Copy>`
    /// proves it `Sized`, but only for the trait's own arguments. Those bounds decide first, so the order of the
    /// bounds does not matter, and they decide even where the declaration leaves the size unknown, when the types
    /// the bindings name agree on a size. Without them, a bound on other arguments, which may yet name the same
    /// types, leaves the size unknown, and so do such a declaration and a constraint whose trait may or may not imply
    /// `Sized`. A bound counts only on the projection's owner, the same type where each is written
    /// (`rustIsProjectionBase`). `P::Name` finds that trait among the bounds on `P`. Only a caller's own generic, as
    /// written or as a call fills a candidate's parameter, is known to leave a relaxed one unsized; an argument may
    /// still fill it with a sized type.
    private func rustProjectionSizing(
        _ projection: RustSizingProjection, in context: RustSizingContext, remaining: inout Int
    ) -> RustApplicability {
        guard let trait = rustProjectionTrait(projection, at: context.site, bounds: context.bounds) else {
            return .uncertain
        }
        let isSized = rustAssociatedTypeIsSized(projection.member, of: trait.origins, reader: context.scope)
        if isSized == true {
            return .applies
        }
        var bindings: [(spelling: String, site: RustTypeSite)] = []
        var otherArguments = false
        var unproven = false
        let base = projection.sitedBase(at: context.site)
        for bound in context.bounds {
            let binding = Self.rustAssociatedBinding(projection.member, in: bound.bound)
            let constraint = Self.rustAssociatedConstraint(projection.member, in: bound.bound)
            guard binding != nil || constraint != nil,
                  rustIsProjectionBase(RustSitedType(spelling: bound.subject, site: bound.site), base)
            else { continue }
            let instance = rustTraitInstance(of: bound)
            guard Self.rustIsSameTrait(instance.origins, trait.origins) else { continue }
            guard rustIsSameTraitInstance(instance, trait) else {
                otherArguments = true
                continue
            }
            let proven = constraint.map { rustConstraintProvesSized($0, in: bound) } ?? false
            if proven == true {
                return .applies
            }
            unproven = unproven || proven == nil
            if let binding {
                bindings.append((binding, bound.site))
            }
        }
        var sizes: Set<RustApplicability> = []
        for binding in bindings {
            sizes.insert(rustTypeSizing(binding.spelling, in: context.reading(at: binding.site), remaining: &remaining))
        }
        if let size = sizes.first, sizes.count == 1 {
            return size
        }
        if otherArguments || unproven || isSized == nil {
            return .uncertain
        }
        // The owner is the context's own generic only as a parameter that the context's item declares where the
        // owner is written, never a type of the generic's name.
        let rigid = projection.callerBase(at: context.site).map { base in
            context.rigid && base.site.binder == context.binder && base.site.parameters.contains(base.spelling)
                && context.parameters[base.spelling] != nil
        } == true
        return rigid ? .different : .uncertain
    }

    /// Whether a constraint's bounds, such as `Copy` in `Walk<Stride: Copy>`, prove its associated type `Sized`:
    /// `Sized` does, and so does a trait that has it as a supertrait (`rustBoundProvesSized`). It is nil when none
    /// does but one may.
    private func rustConstraintProvesSized(_ constraint: [String], in bound: RustSizingBound) -> Bool? {
        let answers = constraint.map { rustBoundProvesSized($0, in: bound.site.module, scope: bound.site.scope) }
        if answers.contains(true) {
            return true
        }
        return answers.contains(nil) ? nil : false
    }

    /// Whether a generic argument is a lifetime, a quote before a name, rather than a char literal such as `'x'`.
    private static func isRustLifetime(_ argument: String) -> Bool {
        guard argument.first == "'" else { return false }
        let name = argument.dropFirst()
        return !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "#" }
    }

    /// The size of a standard type a path names. A primitive that `std::primitive` or `core::primitive` names has
    /// its own size, and the types in the table are sized whatever their arguments.
    private func rustStandardNominalSizing(
        _ segments: [String], absolute: Bool, in context: RustSizingContext
    ) -> RustApplicability {
        guard let path = rustStandardPath(segments, absolute: absolute, in: context) else { return .uncertain }
        let parts = path.components(separatedBy: "::")
        if parts.count == 3, ["std", "core"].contains(parts[0]), parts[1] == "primitive" {
            if parts[2] == "str" {
                return .different
            }
            if Self.rustSizedPrimitives.contains(parts[2]) {
                return .applies
            }
        }
        return Self.rustSizedStandardTypes.contains(path) ? .applies : .uncertain
    }

    /// The path in `std`, `core` or `alloc` of the type a path names, or the name of a builtin prelude type. A
    /// block's own binding of the name comes first, so a block's alias named `Mutex` is no standard lock.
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
    /// in scope takes the primitive's name. Where a crate outside the analysis decides whether one does, the size
    /// is unknown.
    private func rustPrimitiveSizing(_ spelling: String, in context: RustSizingContext) -> RustApplicability? {
        if !RustModules.receiverIndirections(spelling).isEmpty || Self.rustIsFunctionPointer(spelling) {
            return .applies
        }
        let sized = Self.rustSizedPrimitives.contains(spelling)
        guard sized || spelling == "str" else { return nil }
        switch rustPrimitiveBinding(spelling, in: context) {
        case .primitive:
            return sized ? .applies : .different
        case .otherType:
            return nil
        case .unknown:
            return .uncertain
        }
    }

    /// What a primitive's name means in the type namespace where it is read.
    private enum RustPrimitiveBinding {
        /// The primitive type, as when nothing binds the name or only a module or a value does.
        case primitive
        /// Another type that a declaration, an import or a glob brings into scope.
        case otherType
        /// Either, because an import from a crate outside the analysis binds the name to an item it alone knows.
        case unknown
    }

    /// What a primitive's name binds to: a type that a declaration, an import or a glob brings into scope takes the
    /// name. A block's item takes the name only in its block. A type path that names a module falls back to the
    /// primitive, so a module of that name, such as `std::str`, a local `mod u8` or an imported module, leaves the
    /// primitive type as it is, as does an import of the same primitive from `std::primitive`.
    private func rustPrimitiveBinding(_ name: String, in context: RustSizingContext) -> RustPrimitiveBinding {
        guard MemberReferences.isIdentifier(name) else { return .primitive }
        let scope = context.scope
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        let imports: [RustModules.Import]
        switch rustBlockTypeBinding(name, in: context.module, lookup: lookup) {
        case .declared:
            return .otherType
        case let .globbed(globs, _):
            let owners = rustBlockGlobOwners(name, of: globs, in: context.module, file: scope.path)
            return owners?.contains { rustHasTypeAtPath(Self.nominalRustOwner($0)) } == false ? .primitive : .otherType
        case let .imported(block, _):
            imports = block
        case nil:
            let owners = rustQualifiedOwners(name, in: context.module, scope: scope).map(Self.nominalRustOwner)
            if !owners.isEmpty {
                return owners.contains(where: rustHasTypeAtPath) ? .otherType : .primitive
            }
            imports = visibleRustTypeImports(lookup, in: context.module).filter { $0.local == name }
        }
        let bindings = imports.map { rustImportBinding($0, under: name, in: context.module, file: scope.path) }
        if bindings.contains(.otherType) {
            return .otherType
        }
        return bindings.contains(.unknown) ? .unknown : .primitive
    }

    /// Whether a struct, enum, union, trait or alias is at the path, other than one a block declares, which the
    /// index records at its module's path although no path names it.
    private func rustHasTypeAtPath(_ path: RustModules.Module) -> Bool {
        rustIndex?.typePaths.contains(path) == true || (rustTypes[path] ?? []).contains { type in
            !(rustBlockTypes[type.file] ?? []).contains { $0.offset == type.scope.rustOffset }
        }
    }

    /// What an import binds a primitive's name to: another type, or a module, a value only or the same primitive,
    /// which leave the primitive. An import of a crate outside the analysis names a module. An import from `std`,
    /// `core` or `alloc` follows Rust's naming conventions: a snake case name other than a C type's, such as
    /// `atomic`, names a module or a function, and an upper case one names a constant. Any other crate outside the
    /// analysis may break them, as `pub type text_slice = str` does, so what its item is stays unknown.
    private func rustImportBinding(
        _ binding: RustModules.Import, under name: String, in module: RustModules.Module, file: String
    ) -> RustPrimitiveBinding {
        let lookup = rustImportLookup(binding, file: file)
        let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
        let externCrate = binding.externCrate == true
        let targets = rustOwners(written, in: module, lookup: lookup, externCrate: externCrate)
        if !targets.isEmpty {
            return targets.contains { rustHasTypeAtPath(Self.nominalRustOwner($0)) } ? .otherType : .primitive
        }
        guard let expanded = RustModules.expandImports(
            binding.path,
            imports: visibleRustImports(lookup),
            absolute: binding.absolute,
            externCrate: externCrate,
            qualifier: false
        ), let root = expanded.path.first, let leaf = expanded.path.last, isUnanalyzedRustCrate(expanded, in: module)
        else { return .otherType }
        if expanded.path.count == 1 {
            return .primitive
        }
        guard Self.standardRustCrates.contains(root) else { return .unknown }
        if expanded.path.count == 3, expanded.path[1] == "primitive" {
            return leaf == name ? .primitive : .otherType
        }
        let letters = leaf.filter(\.isLetter)
        let snake = letters.allSatisfy(\.isLowercase) && !leaf.hasPrefix("c_")
        return snake || letters.allSatisfy(\.isUppercase) ? .primitive : .otherType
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
