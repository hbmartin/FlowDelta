/// Where a receiver's type is written, which is where its generic arguments are read: the module and scope where
/// their names resolve, and the generic parameters in scope there, which may be any type. A nil module stands for
/// each module that compiles the reader, which reads the type as its own.
package struct RustArgumentSite {
    package var module: RustModules.Module?
    package let scope: MemberScope
    package let parameters: Set<String>
    /// The types that fill some of `parameters`, by name without `r#`, each where it is written, as the arguments of
    /// an alias's use fill its parameters where its target is written.
    package var bindings: [String: RustWrittenType] = [:]

    package init(module: RustModules.Module?, scope: MemberScope, parameters: Set<String>) {
        self.module = module
        self.scope = scope
        self.parameters = parameters
    }
}

/// A type as written, such as a generic argument, and where it is written, which is where its names resolve.
package struct RustWrittenType {
    package let spelling: String
    package let site: RustArgumentSite
}

package extension MemberTypeNames {
    /// Whether the generic arguments that an impl's written self type gives a type, once its aliases are expanded
    /// (`rustAliasedOwner(_:at:)`), and those of a receiver's type, the last segment of its path, differ in one that
    /// each names with a known identity, so that the impl is none of the receiver type's, as an impl for `Token<u8>`
    /// is none of `Token<u16>`'s. Each argument is read where it is written, and the receiver's at `site`, with the
    /// parameters there. A generic parameter, an alias, a type outside the analysis or one whose names do not
    /// resolve may be any type, and so may an argument that is unknown, and every argument when the two types have
    /// different numbers of them, or when a site has no module.
    func rustArgumentsDiffer(
        _ expected: [RustWrittenType?], from receiver: String, at site: RustArgumentSite
    ) -> Bool {
        let supplied = Self.rustArguments(in: receiver)
        guard let reader = site.module, !expected.isEmpty, expected.count == supplied.count else { return false }
        return zip(expected, supplied).contains { expected, supplied in
            guard let expected, let module = expected.site.module,
                  let left = rustArgumentIdentity(
                      expected.spelling, in: module, scope: expected.site.scope, parameters: expected.site.parameters
                  ),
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
