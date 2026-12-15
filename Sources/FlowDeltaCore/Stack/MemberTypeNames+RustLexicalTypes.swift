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
        let owners = rustOwners(name, in: module, lookup: lookup)
        if !owners.isEmpty {
            guard owners.count == 1, let owner = owners.first else { return nil }
            return .indexed(Self.nominalRustOwner(owner))
        }
        let imports = visibleRustTypeImports(lookup, in: module)
        let segments = RustModules.pathSegments(name).map(RustModules.typeStem)
        let matching = imports.filter { $0.local == segments.first }
        let closest = matching.map { $0.scope?.count ?? .max }.min()
        guard matching.filter({ ($0.scope?.count ?? .max) == closest }).count <= 1,
              let expanded = RustModules.expandImports(
                  segments, imports: imports, absolute: name.hasPrefix("::"), qualifier: false
              ), let root = expanded.path.first else { return nil }
        if !expanded.absolute {
            switch root {
            case "crate":
                return .local(.init(crate: module.crate, path: Array(expanded.path.dropFirst())))
            case "self":
                return .local(.init(crate: module.crate, path: module.path + expanded.path.dropFirst()))
            case "super":
                let parents = expanded.path.prefix { $0 == "super" }.count
                guard parents <= module.path.count else { return nil }
                return .local(.init(
                    crate: module.crate, path: Array(module.path.dropLast(parents) + expanded.path.dropFirst(parents))
                ))
            default: break
            }
        }
        // A relative path can also start at a module or item the module declares, as `store::Store` does after
        // `mod store;`.
        if !expanded.absolute, expanded.path.count > 1, hasRustLocalOwner(root, in: module) {
            return .local(.init(crate: module.crate, path: module.path + expanded.path))
        }
        if expanded.expanded || expanded.absolute || expanded.path.count > 1 {
            return .external(expanded.path, absolute: expanded.absolute)
        }
        let block = rustLexicalBlocks[lookup.file, default: []].lazy.filter { $0.contains(lookup.offset) }
            .min { $0.count < $1.count }
        return .lexical(file: lookup.file, module: module, block: block, globs: Set(visibleRustGlobs(lookup)))
    }
}
