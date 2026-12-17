extension MemberTypeNames {
    /// The origins of the trait a name means where it is read, for comparing it with another trait, or none when
    /// they may not say which trait it is. The index records a trait that a block declares at its module's path, as
    /// if it were the module's, so a trait in the analysis is the name's only where the name's lexical binding is
    /// that trait itself, or an explicit import whose path names it (`rustImportNamesTrait`). Where a block binds the
    /// name to its own trait, the trait is unknown, so a block's `Has` is never the module's `Has`, nor another
    /// block's.
    func rustLexicalTraitOrigins(
        _ name: String, in module: RustModules.Module, scope: MemberScope
    ) -> Set<RustTraitOrigin> {
        rustLexicalTraitOrigins(rustTraitOrigins(name, in: module, scope: scope), of: name, in: module, scope: scope)
    }

    /// The origins that `rustTraitOrigins` gives a name, kept only where they say which trait it is
    /// (`rustLexicalTraitOrigins(_:in:scope:)`).
    func rustLexicalTraitOrigins(
        _ origins: Set<RustTraitOrigin>, of name: String, in module: RustModules.Module, scope: MemberScope
    ) -> Set<RustTraitOrigin> {
        guard origins.contains(where: Self.isIndexedRustTrait) else { return origins }
        guard origins.count == 1, case let .indexed(trait)? = origins.first,
              rustLexicalTypeName(name, in: module, scope: scope) == .indexed(trait)
              || rustImportNamesTrait(trait, as: name, in: module, scope: scope)
        else { return [] }
        return origins
    }

    /// Whether the innermost binding of a bare name where it is read is one explicit import, whose path names the
    /// trait where the import is written. So `use crate::Walk;` or `use crate::Walk as Alias;` in a block inside
    /// one that declares its own `Walk` names the module's `Walk`, as an import of another name in the module does.
    /// A block within the import's scope that declares its own trait of the name binds the name instead.
    private func rustImportNamesTrait(
        _ trait: RustModules.Module, as name: String, in module: RustModules.Module, scope: MemberScope
    ) -> Bool {
        guard let bare = Self.rustBareTypeName(name) else { return false }
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        let imports: [RustModules.Import]
        switch rustBlockTypeBinding(bare, in: module, lookup: lookup) {
        case let .imported(found, _):
            imports = found
        case nil:
            imports = visibleRustTypeImports(lookup, in: module).filter { $0.local == bare && $0.scope == nil }
        case .declared, .globbed:
            return false
        }
        guard imports.count == 1, let binding = imports.first else { return false }
        let local = RustModules.Module(crate: module.crate, path: module.path + [bare])
        let shadowed = (rustTypes[local] ?? []).contains { declaration in
            guard declaration.file == lookup.file,
                  let block = rustInnermostBlock(containing: declaration.scope.rustOffset ?? -1, in: lookup.file),
                  block.contains(lookup.offset)
            else { return false }
            return binding.scope?.contains(block.lowerBound) ?? true
        }
        guard !shadowed else { return false }
        let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
        return rustLexicalTypeName(written, in: module, lookup: rustImportLookup(binding, file: lookup.file))
            == .indexed(trait)
    }

    private static func isIndexedRustTrait(_ origin: RustTraitOrigin) -> Bool {
        if case .indexed = origin {
            return true
        }
        return false
    }
}
