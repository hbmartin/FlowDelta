/// What a written type names once its aliases are expanded (`MemberTypeNames.rustAliasedOwner(_:at:)`).
package enum RustAliasedOwner {
    /// The one analyzed type, by its path without generic arguments, with the generic arguments that the written
    /// type, or the last alias on the way, gives it, each where it is written, or nil for one that an alias's
    /// parameter, which nothing fills, may make any type.
    case type(RustModules.Module, arguments: [RustWrittenType?])
    /// An alias whose declaration or target is unknown, or whose target is a parameter that no known type fills,
    /// which may be any type.
    case unknown
}

package extension MemberTypeNames {
    /// The one analyzed type that a type written at `site` names, without its references and generic arguments,
    /// once each alias on the way is replaced by its target, read where the alias is declared. The arguments that a
    /// use of an alias writes, where it writes them, or else the defaults of its parameters, fill its parameters, so
    /// that `type Token<T> = T` names its argument and never a type or a module that its module calls `T`, and an
    /// argument that is a parameter where it is written may be any type. An alias of a reference names the type it
    /// borrows, as a receiver's references are taken apart before its type is named, so that an alias of `&Other`
    /// names `Other`. Nil when the spelling or a target names no one analyzed type, as a path outside the analysis
    /// does. An alias whose declaration or target is unknown, as when configuration predicates gate it, gives
    /// `.unknown`.
    func rustAliasedOwner(_ written: String, at site: RustArgumentSite) -> RustAliasedOwner? {
        var type = RustWrittenType(spelling: RustModules.receiverPointee(written), site: site)
        var arguments = Self.rustWrittenArguments(of: type)
        for _ in 0 ..< 16 {
            guard let module = type.site.module else { return nil }
            let owners = rustQualifiedOwners(type.spelling, in: module, scope: type.site.scope)
            guard owners.count == 1, let owner = owners.first.map(Self.nominalRustOwner) else { return nil }
            guard rustAliases[owner] != nil else { return .type(owner, arguments: arguments) }
            guard let alias = rustSizingDeclaration(of: owner, reader: type.site.scope),
                  case let .tail(target, parameters, _)? = alias.sizing
            else { return .unknown }
            let declared = RustArgumentSite(
                module: alias.module, scope: alias.scope, parameters: Set(parameters.compactMap(\.name))
            )
            let filled = Self.rustFilling(parameters, with: arguments, declared: declared)
            let pointee = RustModules.receiverPointee(target)
            if Self.rustStartsWithParameter(pointee, of: declared) {
                guard declared.parameters.contains(pointee), let argument = filled[pointee] else {
                    return .unknown
                }
                let named = RustModules.receiverPointee(argument.spelling)
                guard !Self.rustStartsWithParameter(named, of: argument.site) else { return .unknown }
                type = RustWrittenType(spelling: named, site: argument.site)
                arguments = Self.rustWrittenArguments(of: type)
            } else {
                type = RustWrittenType(spelling: pointee, site: declared)
                arguments = Self.rustWrittenArguments(of: type).map { argument in
                    guard let argument, declared.parameters.contains(argument.spelling) else { return argument }
                    return filled[argument.spelling]
                }
            }
        }
        return .unknown
    }

    /// Whether a relative path starts with a generic parameter in scope where it is written, as `T` and `T::Item`
    /// do, so that it names no type or module of the parameter's name.
    private static func rustStartsWithParameter(_ spelling: String, of site: RustArgumentSite) -> Bool {
        guard !spelling.hasPrefix("::"), let head = RustModules.pathSegments(spelling).first else { return false }
        return site.parameters.contains(RustModules.typeStem(head))
    }

    /// The generic arguments of a written type's last segment, each where the type is written.
    private static func rustWrittenArguments(of type: RustWrittenType) -> [RustWrittenType?] {
        rustArguments(in: RustModules.pathSegments(type.spelling).last ?? "").map {
            RustWrittenType(spelling: $0, site: type.site)
        }
    }

    /// The types that fill an alias's parameters, by name: the arguments of its use, in order, lifetimes aside, or
    /// else each parameter's default, written where the alias is declared. A parameter that neither fills with a
    /// known type has none.
    private static func rustFilling(
        _ parameters: [RustModules.SizingParameter], with arguments: [RustWrittenType?], declared: RustArgumentSite
    ) -> [String: RustWrittenType] {
        let types = arguments.filter { $0?.spelling.hasPrefix("'") != true }
        var filled: [String: RustWrittenType] = [:]
        for (position, parameter) in parameters.enumerated() {
            guard let name = parameter.name else { continue }
            let argument = position < types.count ? types[position]
                : parameter.defaultType.map { RustWrittenType(spelling: $0, site: declared) }
            if let argument {
                filled[name] = argument
            }
        }
        return filled
    }
}
