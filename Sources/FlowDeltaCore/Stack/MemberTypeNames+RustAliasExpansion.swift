/// What a written type names once its aliases are expanded (`MemberTypeNames.rustAliasedOwner(_:at:)`).
package enum RustAliasedOwner {
    /// The one analyzed type, by its path without generic arguments, with the generic arguments that the written
    /// type, or the last alias on the way, gives it, each where it is written, or nil for one that an alias's
    /// parameter, which nothing fills, may make any type.
    case type(RustModules.Module, arguments: [RustWrittenType?])
    /// An alias whose declaration or target is unknown, or whose target is a parameter that no known type fills, or
    /// a path such as `T::Item` that starts with a parameter, or a qualified projection such as
    /// `<T as Trait>::Item`, which may be any type.
    case unknown
}

package extension MemberTypeNames {
    /// The one analyzed type that a type written at `site` names, without its references and generic arguments,
    /// once each alias on the way is replaced by its target, read where the alias is declared. The arguments that a
    /// use of an alias writes, where it writes them, or else the defaults of its parameters, which can name the
    /// parameters before them, fill its parameters wherever its target names them, as `type Token<T> = T` names its
    /// argument and never a type or a module that its module calls `T`, and `Identity<Token<T>>` gives `Token` the
    /// argument that fills `T`. A raw parameter, such as `r#type`, is the parameter of its name however the target
    /// spells it. An argument that is a parameter where it is written may be any type. An alias of a reference names
    /// the type it borrows, as a receiver's references are taken apart before its type is named, so that an alias of
    /// `&Other` names `Other`. Nil when the spelling or a target names no one analyzed type, as a path outside the
    /// analysis does. An alias whose declaration or target is unknown, as when configuration predicates gate it,
    /// gives `.unknown`, and so does a qualified projection, such as `<u32 as Trait>::Item`, whose impl is not read
    /// here.
    func rustAliasedOwner(_ written: String, at site: RustArgumentSite) -> RustAliasedOwner? {
        var type = RustWrittenType(spelling: RustModules.receiverPointee(written), site: site)
        for step in 0 ..< 16 {
            if step > 0 {
                guard let filled = Self.rustFilled(type) else { return .unknown }
                type = filled
            }
            guard !type.spelling.hasPrefix("<") else { return .unknown }
            guard let module = type.site.module else { return nil }
            let owners = rustQualifiedOwners(type.spelling, in: module, scope: type.site.scope)
            guard owners.count == 1, let owner = owners.first.map(Self.nominalRustOwner) else { return nil }
            let arguments = Self.rustArguments(in: RustModules.pathSegments(type.spelling).last ?? "").map {
                Self.rustBound(RustWrittenType(spelling: $0, site: type.site))
            }
            guard rustAliases[owner] != nil else { return .type(owner, arguments: arguments) }
            guard let alias = rustSizingDeclaration(of: owner, reader: type.site.scope),
                  case let .tail(target, parameters, _)? = alias.sizing
            else { return .unknown }
            let declared = RustArgumentSite(
                module: alias.module, scope: alias.scope, parameters: Set(parameters.compactMap(\.name))
            )
            let filled = Self.rustFilling(parameters, with: arguments, declared: declared)
            type = RustWrittenType(spelling: RustModules.receiverPointee(target), site: filled)
        }
        return .unknown
    }

    /// The type that an alias's target, or a type that it forwards, stands for: the argument that fills the parameter
    /// that it is, where there is one, without its references. Nil for a parameter that nothing fills, which may be
    /// any type, and for a path that only starts with a parameter, such as `T::Item`.
    private static func rustFilled(_ type: RustWrittenType) -> RustWrittenType? {
        guard let bound = rustBound(type) else { return nil }
        let named = RustWrittenType(spelling: RustModules.receiverPointee(bound.spelling), site: bound.site)
        return rustStartsWithParameter(named.spelling, of: named.site) ? nil : named
    }

    /// The type that a written type stands for once a parameter that it is, by its name without `r#`, is replaced
    /// by the argument that fills it, where that argument is written, as often as that takes; nil for a parameter
    /// that nothing fills.
    private static func rustBound(_ type: RustWrittenType) -> RustWrittenType? {
        var type = type
        for _ in 0 ..< 16 {
            let segments = RustModules.pathSegments(type.spelling)
            guard !type.spelling.hasPrefix("::"), segments.count == 1, let name = segments.first,
                  type.site.parameters.contains(name)
            else { return type }
            guard let argument = type.site.bindings[name] else { return nil }
            type = argument
        }
        return nil
    }

    /// Whether a relative path starts with a generic parameter in scope where it is written, as `T` and `T::Item`
    /// do, so that it names no type or module of the parameter's name.
    private static func rustStartsWithParameter(_ spelling: String, of site: RustArgumentSite) -> Bool {
        guard !spelling.hasPrefix("::"), let head = RustModules.pathSegments(spelling).first else { return false }
        return site.parameters.contains(RustModules.typeStem(head))
    }

    /// Where an alias's target is written, with the types that fill its parameters, by name: the arguments of its
    /// use, in order, lifetimes aside, or else each parameter's default, written where the alias is declared, where
    /// the parameters before it are filled. A parameter that neither fills with a known type has none.
    private static func rustFilling(
        _ parameters: [RustModules.SizingParameter], with arguments: [RustWrittenType?], declared: RustArgumentSite
    ) -> RustArgumentSite {
        let types = arguments.filter { $0?.spelling.hasPrefix("'") != true }
        var site = declared
        for (position, parameter) in parameters.enumerated() {
            guard let name = parameter.name else { continue }
            let argument = position < types.count ? types[position]
                : parameter.defaultType.flatMap { rustBound(RustWrittenType(spelling: $0, site: site)) }
            if let argument {
                site.bindings[name] = argument
            }
        }
        return site
    }
}
