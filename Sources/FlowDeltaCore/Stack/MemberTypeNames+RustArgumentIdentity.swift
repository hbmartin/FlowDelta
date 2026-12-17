/// Where a receiver's type is written, which is where its generic arguments are read: the module and scope where
/// their names resolve, and the generic parameters in scope there, which may be any type. A nil module stands for
/// each module that compiles the reader, which reads the type as its own.
package struct RustArgumentSite {
    package var module: RustModules.Module?
    package let scope: MemberScope
    package let parameters: Set<String>

    package init(module: RustModules.Module?, scope: MemberScope, parameters: Set<String>) {
        self.module = module
        self.scope = scope
        self.parameters = parameters
    }
}

/// What a written type names once its aliases are expanded (`MemberTypeNames.rustAliasedOwner`).
package enum RustAliasedOwner: Equatable {
    /// The one analyzed type, by its path without generic arguments, and whether an alias names it, whose generic
    /// arguments then need not be the type's.
    case type(RustModules.Module, aliased: Bool)
    /// An alias whose target is unknown, which may be any type.
    case unknown
}

package extension MemberTypeNames {
    /// Whether an impl's written self type and a receiver's type, the last segment of its path, differ in a generic
    /// argument that each names with a known identity, so that the impl is none of the receiver type's, as an impl
    /// for `Token<u8>` is none of `Token<u16>`'s. Each argument is read where it is written: the impl's in `module`
    /// at `scope`, where `parameters` are the impl's own, and the receiver's at `site`, with the parameters there. A
    /// generic parameter, an alias, a type outside the analysis or one whose names do not resolve may be any type,
    /// and so may every argument when the two types have different numbers of them, or when the site has no module.
    func rustArgumentsDiffer(
        _ written: String,
        in module: RustModules.Module,
        scope: MemberScope,
        parameters: Set<String>,
        from receiver: String,
        at site: RustArgumentSite
    ) -> Bool {
        let expected = Self.rustArguments(in: RustModules.pathSegments(RustModules.receiverPointee(written)).last ?? "")
        let supplied = Self.rustArguments(in: receiver)
        guard let reader = site.module, !expected.isEmpty, expected.count == supplied.count else { return false }
        return zip(expected, supplied).contains { expected, supplied in
            guard let left = rustArgumentIdentity(expected, in: module, scope: scope, parameters: parameters),
                  let right = rustArgumentIdentity(supplied, in: reader, scope: site.scope, parameters: site.parameters)
            else { return false }
            return left != right
        }
    }

    /// The generic parameters that a Rust callable's signature can name, its own and those of the impl or trait that
    /// declares it, or nil when its signature is unknown.
    func rustSignatureParameters(of entity: SourceEntity) -> Set<String>? {
        rustSignatures[entity.path]?[entity.body.range.start.utf16Offset]?.typeParameters
    }

    /// The one analyzed type that a written type names, without its generic arguments, once each alias on the way
    /// is replaced by its target, resolved where the alias is declared. Nil when the spelling or a target names no
    /// one analyzed type, as a path outside the analysis does. An alias whose declaration or target is unknown, as
    /// when configuration predicates gate it, or one whose target is a reference, gives `.unknown`.
    func rustAliasedOwner(
        _ spelling: String, in module: RustModules.Module, scope: MemberScope
    ) -> RustAliasedOwner? {
        var owners = rustQualifiedOwners(spelling, in: module, scope: scope)
        var aliased = false
        for _ in 0 ..< 16 {
            guard owners.count == 1, let owner = owners.first.map(Self.nominalRustOwner) else { return nil }
            guard rustAliases[owner] != nil else { return .type(owner, aliased: aliased) }
            aliased = true
            guard let alias = rustSizingDeclaration(of: owner, reader: scope),
                  case let .tail(target, _, _)? = alias.sizing, RustModules.receiverIndirections(target).isEmpty
            else { return .unknown }
            owners = rustQualifiedOwners(target, in: alias.module, scope: alias.scope)
        }
        return .unknown
    }

    /// The identity of a generic argument that names one type whatever scope reads it: the one analyzed type, not
    /// an alias, that its path names, or a primitive or builtin prelude type that nothing in scope rebinds. A block's
    /// own type of a primitive's name is that block's, and a glob in scope may bring in another crate's type of that
    /// name, as a dependency may export `pub type u8 = u16` (`rustGlobsMaySupply`), unless an analyzed item answers
    /// to the name. Nil for a parameter in `parameters`, and for any other argument, such as a reference or a tuple.
    private func rustArgumentIdentity(
        _ spelling: String, in module: RustModules.Module, scope: MemberScope, parameters: Set<String>
    ) -> RustLexicalTypeName? {
        let segments = RustModules.pathSegments(spelling)
        guard let head = segments.first.map(RustModules.typeStem), MemberReferences.isIdentifier(head),
              !Self.rustTypeKeywords.contains(head), spelling.hasPrefix("::") || !parameters.contains(head)
        else { return nil }
        let name = rustLexicalTypeName(spelling, in: module, scope: scope)
        switch name {
        case let .indexed(owner)?:
            return rustAliases[owner] == nil ? name : nil
        case let .external(path, absolute: false)? where path.count == 1:
            return name
        case .lexical? where segments.count == 1 && Self.rustPrimitiveNames.contains(head):
            let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
            if case .declared? = rustBlockTypeBinding(head, in: module, lookup: lookup) {
                return nil
            }
            let globs = visibleRustGlobs(lookup).map { RustModules.LocatedUse(file: lookup.file, entry: $0) }
            var visited: Set<RustModules.Module> = []
            guard !rustGlobsMaySupply(head, globs: globs, in: module, reader: module, visited: &visited) else {
                return nil
            }
            return .external([head], absolute: false)
        default:
            return nil
        }
    }

    /// Whether one of a module's globs may bring in a type of a primitive's name: a glob of a crate outside the
    /// analysis other than `std`, `core` or `alloc`, or of an analyzed module that declares or imports the name, or
    /// that has such a glob of its own that `reader` can see. A glob whose module does not resolve may bring in
    /// anything.
    private func rustGlobsMaySupply(
        _ name: String,
        globs: [RustModules.LocatedUse<RustModules.Glob>],
        in module: RustModules.Module,
        reader: RustModules.Module?,
        visited: inout Set<RustModules.Module>
    ) -> Bool {
        guard let index = rustIndex else { return false }
        for located in globs {
            if let path = rustExternalGlobPath(located, in: module) {
                guard let root = path.first, Self.standardRustCrates.contains(root) else { return true }
                continue
            }
            let glob = located.entry
            let lookup = RustLookup(file: located.file, inline: glob.module, offset: glob.scope?.lowerBound ?? -1)
            let written = (glob.absolute ? "::" : "") + glob.path.joined(separator: "::")
            let targets = rustOwners(written, in: module, lookup: lookup)
            guard !targets.isEmpty else { return true }
            for target in targets where visited.insert(target).inserted {
                let item = RustModules.Module(crate: target.crate, path: target.path + [name])
                let readsPrivate = reader?.isWithin(target) == true
                let imports = (readsPrivate ? index.moduleImports : index.exports)[target, default: []]
                let imported = imports.contains { $0.entry.local == name }
                if rustTypes[item] != nil || rustAliases[item] != nil || imported {
                    return true
                }
                let nested = Array((readsPrivate ? index.moduleGlobs : index.exportGlobs)[target, default: []])
                let audience = reader?.commonAncestor(with: target)
                if rustGlobsMaySupply(name, globs: nested, in: target, reader: audience, visited: &visited) {
                    return true
                }
            }
        }
        return false
    }
}

package extension RustResultType {
    /// Where the result's type is written, which is where its generic arguments are read, with the generic
    /// parameters of the callable that declares it.
    var site: RustArgumentSite {
        RustArgumentSite(module: module, scope: scope, parameters: parameters)
    }
}

package extension RustModules.CallableSignature {
    /// The type parameters of the impl that declares the callable, which its written self type can name; nil
    /// outside an impl.
    var implementationParameters: Set<String>? {
        implementation?.typeParameters
    }
}
