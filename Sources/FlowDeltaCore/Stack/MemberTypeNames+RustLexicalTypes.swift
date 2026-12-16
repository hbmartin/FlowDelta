extension MemberTypeNames {
    /// An explicit import can prove that an unindexed local trait is in scope at both offsets. Each import counts
    /// by its own path, so one that an inner block's binding of the same name shadows still does.
    package func rustUnindexedTraitIsVisible(
        _ trait: String, in module: RustModules.Module, declared: MemberScope, reader: MemberScope
    ) -> Bool {
        guard case let .local(target) = rustLexicalTypeName(trait, in: module, scope: declared) else { return false }
        let lookup = RustLookup(file: reader.path, inline: reader.rustInlineModule, offset: reader.rustOffset ?? -1)
        return (visibleRustImports(lookup) + visibleRustAnonymousImports(lookup)).contains { binding in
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
        if let bare = Self.rustBareTypeName(name) {
            switch rustBlockTypeBinding(bare, in: module, lookup: lookup) {
            case let .declared(_, block):
                return .lexical(file: lookup.file, module: module, block: block, globs: [])
            case let .globbed(globs, block):
                guard let owners = rustBlockGlobOwners(bare, of: globs, in: module, file: lookup.file) else {
                    return .lexical(file: lookup.file, module: module, block: block, globs: Set(globs))
                }
                return owners.count == 1 ? owners.first.map { .indexed(Self.nominalRustOwner($0)) } : nil
            case .imported, nil:
                break
            }
        }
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
    /// unless a glob in scope may bring in another type of that name: any glob but a standard module's, or that of a
    /// standard module that declares its own such type, as `std::io` and `std::thread` each declare a one-parameter
    /// `Result`. Any other standard module's glob brings in the same item under such a name, if any. Any other name
    /// keeps the block, module and globs it is read in.
    private func rustBareName(
        _ name: String, in module: RustModules.Module, lookup: RustLookup
    ) -> RustLexicalTypeName {
        let globs = visibleRustGlobs(lookup)
        if Self.rustStandardNames.contains(name), globs.allSatisfy({ glob in
            rustExternalGlobPath(.init(file: lookup.file, entry: glob), in: module)
                .flatMap { Self.rustStandardGlobRebinds(name, path: $0) } == false
        }) {
            return .external([name], absolute: false)
        }
        let block = rustInnermostBlock(containing: lookup.offset, in: lookup.file)
        return .lexical(file: lookup.file, module: module, block: block, globs: Set(globs))
    }

    private func rustInnermostBlock(containing offset: Int, in file: String) -> Range<Int>? {
        rustLexicalBlocks[file, default: []].lazy.filter { $0.contains(offset) }.min { $0.count < $1.count }
    }

    /// What binds a bare type name in a block around a reader.
    enum RustBlockTypeBinding {
        /// The structs, enums, unions or aliases of the name that the block declares, one for each configuration.
        case declared([RustModules.SizingDeclaration], block: Range<Int>)
        /// The block's imports of the name in the type namespace.
        case imported([RustModules.Import], block: Range<Int>)
        /// The block's globs that may bring the name in.
        case globbed([RustModules.Glob], block: Range<Int>)
    }

    /// What binds a bare type name in the innermost block around the reader that binds it. A block binds the name
    /// with its own item or alias of that name, else with its import of the name in the type namespace, else with a
    /// glob that may bring the name in. An import of only a value binds no type. The result is nil when no block
    /// binds the name, so that the module's scope decides.
    func rustBlockTypeBinding(
        _ name: String, in module: RustModules.Module, lookup: RustLookup
    ) -> RustBlockTypeBinding? {
        let blocks = rustLexicalBlocks[lookup.file, default: []].filter { $0.contains(lookup.offset) }
            .sorted { $0.count < $1.count }
        guard !blocks.isEmpty else { return nil }
        let declared = (rustBlockTypes[lookup.file] ?? []).filter { declaration in
            declaration.path.last == name && declaration.path.dropLast().elementsEqual(lookup.inline)
        }
        let named = visibleRustImports(lookup).contains { $0.local == name && $0.scope != nil }
        let imports = named ? visibleRustTypeImports(lookup, in: module).filter { $0.local == name } : []
        let globs = visibleRustGlobs(lookup).filter { $0.scope != nil }
        for block in blocks {
            let items = declared.filter { $0.block == block }
            if !items.isEmpty {
                return .declared(items, block: block)
            }
            let imported = imports.filter { $0.scope == block }
            if !imported.isEmpty {
                return .imported(imported, block: block)
            }
            let globbed = globs.filter { glob in
                glob.scope == block && rustGlobMayBind(name, glob: glob, in: module, file: lookup.file)
            }
            if !globbed.isEmpty {
                return .globbed(globbed, block: block)
            }
        }
        return nil
    }

    /// The items that a block's globs of analyzed modules bring in under a name, or nil when one of the globs reads
    /// a crate outside the analysis.
    func rustBlockGlobOwners(
        _ name: String, of globs: [RustModules.Glob], in module: RustModules.Module, file: String
    ) -> Set<RustModules.Module>? {
        var owners: Set<RustModules.Module> = []
        for glob in globs {
            guard rustExternalGlobPath(.init(file: file, entry: glob), in: module) == nil else { return nil }
            owners.formUnion(rustGlobbedOwners(name, of: glob, in: module, file: file))
        }
        return owners
    }

    /// Whether a block's glob may bring in a type name. A glob of an analyzed module does when the module has an
    /// item or an import of that name. Another crate's glob may bring in any name but a primitive's, except that a
    /// standard module's glob brings in a builtin prelude name only as the same item, unless the module declares its
    /// own type of that name.
    private func rustGlobMayBind(
        _ name: String, glob: RustModules.Glob, in module: RustModules.Module, file: String
    ) -> Bool {
        guard let path = rustExternalGlobPath(.init(file: file, entry: glob), in: module) else {
            return !rustGlobbedOwners(name, of: glob, in: module, file: file).isEmpty
        }
        if Self.rustStandardNames.contains(name), let rebinds = Self.rustStandardGlobRebinds(name, path: path) {
            return rebinds
        }
        return !Self.rustPrimitiveNames.contains(name)
    }

    /// Whether a builtin prelude type's name, which no item or import in scope binds, may name another type where
    /// it is read: a block binds it with its own alias or a glob, or a glob of a standard module that declares its
    /// own type of that name is in scope.
    func rustPreludeTypeIsRebound(_ name: String, in module: RustModules.Module, lookup: RustLookup) -> Bool {
        rustBlockTypeBinding(name, in: module, lookup: lookup) != nil || visibleRustGlobs(lookup).contains { glob in
            rustExternalGlobPath(.init(file: lookup.file, entry: glob), in: module)
                .flatMap { Self.rustStandardGlobRebinds(name, path: $0) } == true
        }
    }

    private func rustGlobbedOwners(
        _ name: String, of glob: RustModules.Glob, in module: RustModules.Module, file: String
    ) -> Set<RustModules.Module> {
        let written = (glob.absolute ? "::" : "") + (glob.path + [name]).joined(separator: "::")
        let lookup = RustLookup(file: file, inline: glob.module, offset: glob.scope?.lowerBound ?? -1)
        return rustOwners(written, in: module, lookup: lookup)
    }

    /// The name a spelling of one relative path segment names, without its generic arguments.
    static func rustBareTypeName(_ spelling: String) -> String? {
        let segments = RustModules.pathSegments(spelling)
        guard !spelling.hasPrefix("::"), segments.count == 1, let name = segments.first.map(RustModules.typeStem),
              MemberReferences.isIdentifier(name)
        else { return nil }
        return name
    }

    private static let rustPrimitiveNames: Set<String> = [
        "bool", "char", "str", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize"
    ]

    /// The primitive types and the builtin prelude's traits and types.
    private static let rustStandardNames = rustPrimitiveNames.union(preludeTraits).union(standardRustTypes.keys)

    /// Whether a glob of a standard module, by the module's full path, brings in its own type of a builtin prelude
    /// name, or nil for another crate's glob. A glob of any other standard module brings in the prelude's item under
    /// such a name, if any.
    private static func rustStandardGlobRebinds(_ name: String, path: [String]) -> Bool? {
        guard let root = path.first, standardRustCrates.contains(root) else { return nil }
        return rustStandardGlobTypes[name]?.contains(Array(path.dropFirst())) == true
    }

    /// The standard modules, by their paths from the crate, that declare their own type of a builtin prelude name,
    /// by that name, as `std::io` and `std::thread` each declare a one-parameter `Result`.
    private static let rustStandardGlobTypes: [String: Set<[String]>] = [
        "Result": [["fmt"], ["io"], ["thread"]]
    ]

    /// Keywords that a type or bound can contain, which mean the same in every scope.
    static let rustTypeKeywords: Set<String> = ["as", "const", "dyn", "extern", "fn", "for", "impl", "mut", "unsafe"]
}
