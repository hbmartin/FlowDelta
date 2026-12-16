extension MemberTypeNames {
    /// An explicit import can prove that an unindexed local trait is in scope at both offsets.
    package func rustUnindexedTraitIsVisible(
        _ trait: String, in module: RustModules.Module, declared: MemberScope, reader: MemberScope
    ) -> Bool {
        guard case let .local(target) = rustLexicalTypeName(trait, in: module, scope: declared) else { return false }
        let lookup = RustLookup(file: reader.path, inline: reader.rustInlineModule, offset: reader.rustOffset ?? -1)
        if Set(visibleRustImports(lookup).map(\.local)).contains(where: {
            rustLexicalTypeName($0, in: module, lookup: lookup) == .local(target)
        }) {
            return true
        }
        return visibleRustAnonymousImports(lookup).contains { binding in
            let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
            return rustLexicalTypeName(written, in: module, lookup: rustImportLookup(binding, file: lookup.file))
                == .local(target)
        }
    }

    enum RustLexicalTypeName: Equatable {
        case indexed(RustModules.Module)
        case local(RustModules.Module)
        /// A path outside the analyzed crates. A primitive or builtin prelude name that nothing in scope rebinds is
        /// its only segment, and means the same in every scope.
        case external([String], absolute: Bool)
        case lexical(file: String, module: RustModules.Module, block: Range<Int>?, globs: Set<RustModules.Glob>)
    }

    /// The binding of an identifier used in a bound, including the lexical context of an opaque bare name.
    func rustLexicalTypeName(
        _ name: String, in module: RustModules.Module, scope: MemberScope
    ) -> RustLexicalTypeName? {
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        return rustLexicalTypeName(name, in: module, lookup: lookup)
    }

    private func rustLexicalTypeName(
        _ name: String, in module: RustModules.Module, lookup: RustLookup
    ) -> RustLexicalTypeName? {
        if let item = rustItemName(name, in: module, lookup: lookup) {
            return item
        }
        let imports = visibleRustTypeImports(lookup, in: module)
        let segments = RustModules.pathSegments(name).map(RustModules.typeStem)
        let matching = imports.filter { $0.local == segments.first }
        let closest = matching.map { $0.scope?.count ?? .max }.min()
        guard matching.filter({ ($0.scope?.count ?? .max) == closest }).count <= 1,
              let expanded = RustModules.expandImports(
                  segments, imports: imports, absolute: name.hasPrefix("::"), qualifier: false
              ), let root = expanded.path.first else { return nil }
        if !expanded.absolute, let local = rustLocalPathName(expanded.path, in: module) {
            return local
        }
        if expanded.expanded || expanded.absolute || expanded.path.count > 1 {
            return .external(expanded.path, absolute: expanded.absolute)
        }
        return rustBareName(root, in: module, lookup: lookup)
    }

    /// The indexed item a name binds to, nil when no item in view has the name, or an inner nil when several do.
    /// The index records an item a block declares in the enclosing module, but it binds a bare name only inside
    /// that block, which is then its identity.
    private func rustItemName(
        _ name: String, in module: RustModules.Module, lookup: RustLookup
    ) -> RustLexicalTypeName?? {
        let owners = rustOwners(name, in: module, lookup: lookup)
        guard let owner = owners.first else { return nil }
        guard owners.count == 1 else { return .some(nil) }
        let nominal = Self.nominalRustOwner(owner)
        guard !name.hasPrefix("::"), RustModules.pathSegments(name).count == 1 else { return .indexed(nominal) }
        let declarations = rustTypes[nominal] ?? []
        let blocks = declarations.map { rustInnermostBlock(containing: $0.scope.rustOffset ?? -1, in: $0.file) }
        let enclosing = zip(declarations, blocks).compactMap { declaration, block in
            block.flatMap { declaration.file == lookup.file && $0.contains(lookup.offset) ? $0 : nil }
        }
        if let block = enclosing.min(by: { $0.count < $1.count }) {
            return .lexical(file: lookup.file, module: module, block: block, globs: [])
        }
        return declarations.isEmpty || blocks.contains(nil) ? .indexed(nominal) : nil
    }

    /// The local item a relative path names from `crate`, `self`, `super`, or a module or item that `module`
    /// declares, as `store::Store` does after `mod store;`. It is nil for any other path, and an inner nil for a
    /// path above the crate's root.
    private func rustLocalPathName(_ path: [String], in module: RustModules.Module) -> RustLexicalTypeName?? {
        guard let root = path.first else { return nil }
        switch root {
        case "crate":
            return .local(.init(crate: module.crate, path: Array(path.dropFirst())))
        case "self":
            return .local(.init(crate: module.crate, path: module.path + path.dropFirst()))
        case "super":
            let parents = path.prefix { $0 == "super" }.count
            guard parents <= module.path.count else { return .some(nil) }
            return .local(.init(
                crate: module.crate, path: Array(module.path.dropLast(parents) + path.dropFirst(parents))
            ))
        default:
            guard path.count > 1, hasRustLocalOwner(root, in: module) else { return nil }
            return .local(.init(crate: module.crate, path: module.path + path))
        }
    }

    /// A bare name that no item or import binds. A primitive or builtin prelude name has one identity everywhere
    /// unless another crate's glob, which may export any name, is in scope. A standard module's glob brings in the
    /// same item under such a name, or a `Result` alias with another number of parameters, which the same spelling
    /// cannot name. Any other name keeps the block, module and globs it is read in.
    private func rustBareName(
        _ name: String, in module: RustModules.Module, lookup: RustLookup
    ) -> RustLexicalTypeName {
        let globs = visibleRustGlobs(lookup)
        if Self.rustStandardNames.contains(name), globs.allSatisfy({ glob in
            rustExternalGlobPath(.init(file: lookup.file, entry: glob), in: module)?.first
                .map(Self.standardRustCrates.contains) == true
        }) {
            return .external([name], absolute: false)
        }
        let block = rustInnermostBlock(containing: lookup.offset, in: lookup.file)
        return .lexical(file: lookup.file, module: module, block: block, globs: Set(globs))
    }

    private func rustInnermostBlock(containing offset: Int, in file: String) -> Range<Int>? {
        rustLexicalBlocks[file, default: []].lazy.filter { $0.contains(offset) }.min { $0.count < $1.count }
    }

    /// The primitive types and the builtin prelude's traits and types.
    private static let rustStandardNames = Set([
        "bool", "char", "str", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize"
    ]).union(preludeTraits).union(standardRustTypes.keys)

    /// Keywords that a type or bound can contain, which mean the same in every scope.
    static let rustTypeKeywords: Set<String> = ["as", "const", "dyn", "extern", "fn", "for", "impl", "mut", "unsafe"]
}
