extension MemberTypeNames {
    /// Where a type whose size follows its declaration is declared, and what that declaration says.
    struct RustSizingDeclaration {
        /// The module the declaration is in, where the names in its tail resolve.
        let module: RustModules.Module
        let scope: MemberScope
        let sizing: RustModules.NominalSizing?
    }

    /// Records each alias at its full path in each crate that includes its file.
    mutating func recordRustSizingDeclarations(_ declarations: [RustModules.SizingDeclaration], in file: String) {
        for declaration in declarations {
            for location in rustIndex?.modules(at: file) ?? [] {
                let path = RustModules.Module(crate: location.crate, path: location.path + declaration.path)
                rustAliases[path, default: []].append(.init(file: file, declaration: declaration))
            }
        }
    }

    /// The one struct, enum, union or alias at a type's full path. `reader` gives an alias's scope its side.
    func rustSizingDeclaration(of owner: RustModules.Module, reader: MemberScope) -> RustSizingDeclaration? {
        let types = rustTypes[owner] ?? []
        let aliases = rustAliases[owner] ?? []
        guard types.count + aliases.count == 1 else { return nil }
        let module = RustModules.Module(crate: owner.crate, path: Array(owner.path.dropLast()))
        if let type = types.first {
            return RustSizingDeclaration(module: module, scope: type.scope, sizing: type.sizing)
        }
        guard let alias = aliases.first else { return nil }
        let scope = MemberScope(
            rustPath: alias.file,
            inlineModule: Array(alias.declaration.path.dropLast()),
            side: reader.side,
            isTest: rustIndex?.isTest(alias.file) ?? SourcePathRole.isTest(alias.file)
        )
        return RustSizingDeclaration(
            module: module, scope: scope.atRustOffset(alias.declaration.offset), sizing: alias.declaration.sizing
        )
    }
}

extension MemberScope {
    /// A Rust reader in a file's inline module, before an offset gives it a place.
    init(rustPath path: String, inlineModule: [String], side: MemberIndex.Side, isTest: Bool) {
        self.path = path
        typePath = []
        family = .rust
        self.side = side
        self.isTest = isTest
        rustInlineModule = inlineModule
    }
}
