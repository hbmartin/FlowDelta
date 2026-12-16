extension MemberTypeNames {
    /// The origins of the trait a name means where it is read, for comparing it with another trait, or none when
    /// they may not say which trait it is. The index records a trait that a block declares at its module's path, as
    /// if it were the module's, so a trait in the analysis is the name's only where the name's lexical binding is
    /// that trait itself. Where a block binds the name to its own trait, the trait is unknown, so a block's `Has` is
    /// never the module's `Has`, nor another block's.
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
        else { return [] }
        return origins
    }

    private static func isIndexedRustTrait(_ origin: RustTraitOrigin) -> Bool {
        if case .indexed = origin {
            return true
        }
        return false
    }
}
