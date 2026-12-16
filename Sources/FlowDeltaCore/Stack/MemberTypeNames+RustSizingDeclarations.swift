extension MemberTypeNames {
    /// Where a type whose size follows its declaration is declared, and what that declaration says.
    struct RustSizingDeclaration {
        /// The module the declaration is in, where the names in its tail resolve.
        let module: RustModules.Module
        let scope: MemberScope
        let sizing: RustModules.NominalSizing?
    }

    /// A trait bound on a type, with the module and scope where its trait's name resolves.
    struct RustSizingBound {
        let subject: String
        let bound: String
        let module: RustModules.Module
        let scope: MemberScope
    }

    /// An associated type that a sizing spelling names: `P::Name` for a type parameter `P`, or
    /// `<T as Trait>::Name`, which names its trait.
    struct RustSizingProjection {
        let base: String
        let trait: String?
        let member: String
    }

    /// Records each alias, and the associated types of each trait a module declares, at its full path in each crate
    /// that includes its file. A trait in a block is not at its module's path, so its associated types say nothing
    /// about a trait of the same name there.
    mutating func recordRustSizingFacts(_ facts: RustModules.SizingFacts?, in file: String) {
        let locations = rustIndex?.modules(at: file) ?? []
        for declaration in facts?.aliases ?? [] {
            for location in locations {
                let path = RustModules.Module(crate: location.crate, path: location.path + declaration.path)
                rustAliases[path, default: []].append(.init(file: file, declaration: declaration))
            }
        }
        rustBlockTypes[file] = facts?.blockTypes
        for associated in facts?.associatedTypes ?? [] where associated.block == nil {
            for location in locations {
                let trait = RustModules.Module(crate: location.crate, path: location.path + associated.trait)
                rustTraitAssociatedTypes[trait, default: []].append(associated)
            }
        }
    }

    /// The one struct, enum, union or alias at a type's full path. `reader` gives an alias's scope its side. A type
    /// that a block declares is recorded at its module's path, but no path names it.
    func rustSizingDeclaration(of owner: RustModules.Module, reader: MemberScope) -> RustSizingDeclaration? {
        let types = (rustTypes[owner] ?? []).filter { type in
            !(rustBlockTypes[type.file] ?? []).contains { $0.offset == type.scope.rustOffset }
        }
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

    /// The declarations of a bare type name in the innermost block around the reader that declares it, unless an
    /// import in a block inside that one rebinds the name. The reader shares the block's file and inline module.
    func rustBlockSizingDeclarations(
        named name: String, in module: RustModules.Module, reader: MemberScope
    ) -> [RustSizingDeclaration] {
        guard let offset = reader.rustOffset else { return [] }
        let enclosing = (rustBlockTypes[reader.path] ?? []).filter { declaration in
            declaration.path.last == name && declaration.path.dropLast().elementsEqual(reader.rustInlineModule)
                && declaration.block?.contains(offset) == true
        }
        guard let innermost = enclosing.compactMap(\.block).min(by: { $0.count < $1.count }) else { return [] }
        let lookup = RustLookup(file: reader.path, inline: reader.rustInlineModule, offset: offset)
        let rebound = visibleRustImports(lookup).contains { binding in
            binding.local == name && (binding.scope?.count ?? .max) < innermost.count
        }
        guard !rebound else { return [] }
        return enclosing.filter { $0.block == innermost }.map {
            RustSizingDeclaration(module: module, scope: reader.atRustOffset($0.offset), sizing: $0.sizing)
        }
    }

    /// Whether the trait declares the associated type `name` `Sized`: false when it relaxes it with `?Sized` and no
    /// other bound implies `Sized`, and nil when the trait is unknown or declares no such type. The standard traits
    /// declare those in the table.
    func rustAssociatedTypeIsSized(_ name: String, of origins: Set<RustTraitOrigin>) -> Bool? {
        guard origins.count == 1, let origin = origins.first else { return nil }
        switch origin {
        case let .standard(path):
            return Self.standardRustAssociatedTypes[path]?[name]
        case let .indexed(trait):
            let relaxed = Set(rustTraitAssociatedTypes[trait, default: []].filter { $0.name == name }.map(\.relaxed))
            return relaxed.count == 1 ? relaxed.first.map { !$0 } : nil
        default:
            return nil
        }
    }

    /// The associated type a spelling names, if it is `<T as Trait>::Name` or `P::Name` for a parameter `P`.
    static func rustSizingProjection(_ spelling: String, isParameter: (String) -> Bool) -> RustSizingProjection? {
        if spelling.hasPrefix("<") {
            let syntax = RustTypeSpelling(spelling)
            guard let split = syntax.topLevelOffsets().first(where: { syntax.matches("::", at: $0) }),
                  let qualified = RustModules.qualifiedTrait(in: syntax.text(0 ..< split))
            else { return nil }
            let member = syntax.normalized(split + 2 ..< syntax.count)
            guard MemberReferences.isIdentifier(member) else { return nil }
            return RustSizingProjection(base: rustNormalized(qualified.owner), trait: qualified.trait, member: member)
        }
        let segments = RustModules.pathSegments(spelling)
        guard segments.count == 2, !spelling.hasPrefix("::"), isParameter(segments[0]),
              MemberReferences.isIdentifier(segments[1])
        else { return nil }
        return RustSizingProjection(base: segments[0], trait: nil, member: segments[1])
    }

    /// In a trait's own function, `Self::Name` is `<Self as Trait>::Name`, which the trait itself declares.
    static func rustTraitSelfProjection(_ subject: String, own: RustSelfContext) -> String? {
        let segments = RustModules.pathSegments(subject)
        guard own.implementation == nil, !own.spelling.isEmpty, segments.count == 2, segments[0] == "Self",
              MemberReferences.isIdentifier(segments[1])
        else { return nil }
        return "<Self as \(own.spelling)>::\(segments[1])"
    }

    /// The trait a bound names, without the arguments of `Fn` sugar such as `FnOnce() -> u8`.
    static func rustBoundTrait(_ bound: String) -> String {
        let syntax = RustTypeSpelling(bound)
        guard let open = syntax.topLevelOffsets().first(where: { syntax.matches("(", at: $0) }), open > 0 else {
            return bound
        }
        return syntax.normalized(0 ..< open)
    }

    /// The type a bound such as `Deref<Target = str>` binds to its trait's associated type `member`.
    static func rustAssociatedBinding(_ member: String, in bound: String) -> String? {
        let arguments = rustArguments(in: RustModules.pathSegments(bound).last ?? "")
        return arguments.lazy.compactMap { argument -> String? in
            let syntax = RustTypeSpelling(argument)
            guard let equals = syntax.topLevelOffsets().first(where: { syntax.matches("=", at: $0) }),
                  syntax.normalized(0 ..< equals) == member
            else { return nil }
            return syntax.normalized(equals + 1 ..< syntax.count)
        }.first
    }

    /// Whether each associated type of a standard trait is `Sized`, by the trait's path from its crate.
    private static let standardRustAssociatedTypes: [[String]: [String: Bool]] = {
        var table: [[String]: [String: Bool]] = [
            ["Iterator"]: ["Item": true],
            ["IntoIterator"]: ["Item": true, "IntoIter": true],
            ["future", "Future"]: ["Output": true],
            ["future", "IntoFuture"]: ["Output": true],
            ["str", "FromStr"]: ["Err": true],
            ["TryFrom"]: ["Error": true],
            ["TryInto"]: ["Error": true],
            ["FnOnce"]: ["Output": true],
            ["ops", "Deref"]: ["Target": false],
            ["ops", "Index"]: ["Output": false]
        ]
        let operators = ["Add", "Sub", "Mul", "Div", "Rem", "Neg", "Not", "BitAnd", "BitOr", "BitXor", "Shl", "Shr"]
        for name in operators {
            table[["ops", name]] = ["Output": true]
        }
        return table
    }()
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
