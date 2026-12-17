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

    /// The identity of a generic argument that names one type whatever scope reads it: the one analyzed type, not
    /// an alias, that its path names, or a primitive or builtin prelude type that nothing in scope rebinds. A glob
    /// in scope that reads another module leaves a primitive's name unbound unless an analyzed item answers to it, as
    /// no module declares its own type under such a name, but a block's own type of the name is that block's. Nil
    /// for a parameter in `parameters`, and for any other argument, such as a reference or a tuple.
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
            return .external([head], absolute: false)
        default:
            return nil
        }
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
