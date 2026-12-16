extension MemberTypeNames {
    /// Where a type whose size follows its declaration is declared, and what that declaration says.
    struct RustSizingDeclaration {
        /// The module the declaration is in, where the names in its tail resolve.
        let module: RustModules.Module
        let scope: MemberScope
        let sizing: RustModules.NominalSizing?
    }

    /// The item that declares a set of generic parameters, by its file and offset: a caller's function, whose
    /// parameters include its impl's, a candidate's, or a struct or an alias. A parameter is the same type only as the
    /// parameter of its name that the same item declares.
    struct RustBinder: Hashable {
        let file: String
        let offset: Int

        init(_ scope: MemberScope) {
            file = scope.path
            offset = scope.rustOffset ?? -1
        }
    }

    /// Where a type is written: the module and scope where its names resolve, and the generic parameters in scope
    /// there, with the item that declares them. A parameter names no type of its name.
    struct RustTypeSite {
        let module: RustModules.Module
        let scope: MemberScope
        var parameters: Set<String> = []
        var binder: RustBinder?
    }

    /// The types a call fills an item's generic parameters with, by parameter, as the caller writes them at `site`.
    struct RustSubstitution {
        let types: [String: String]
        let site: RustTypeSite
    }

    /// A type as written at a site, where a substitution may fill the site's parameters.
    struct RustSitedType {
        let spelling: String
        let site: RustTypeSite
        var substitution: RustSubstitution?
    }

    /// A trait bound on a type, with where it is written, which is where its trait's name resolves.
    struct RustSizingBound {
        let subject: String
        let bound: String
        let site: RustTypeSite
    }

    /// An associated type that a sizing spelling names: `P::Name` for a type parameter `P`, or
    /// `<T as Trait>::Name`, which names its trait.
    struct RustSizingProjection {
        let base: String
        let trait: String?
        let member: String
        /// Where the projection is written, where `trait` and its arguments resolve, when it is sized at another
        /// site, such as a candidate's bound sized for its caller.
        var written: RustTypeSite?
        /// The types a call fills the parameters of `written` with, as the caller writes them.
        var substitution: RustSubstitution?

        /// The projection's owner as written, at `site` unless the projection is written elsewhere.
        func sitedBase(at site: RustTypeSite) -> RustSitedType {
            RustSitedType(spelling: base, site: written ?? site, substitution: written == nil ? nil : substitution)
        }

        /// The caller's type that the owner is, with where it is written: the owner itself, at `site` or where the
        /// projection is written, or for a parameter of the site where the projection is written, the caller's type
        /// that the call fills it with, where the caller writes it, if any.
        func callerBase(at site: RustTypeSite) -> RustSitedType? {
            guard let written else { return RustSitedType(spelling: base, site: site) }
            guard written.parameters.contains(base) else { return RustSitedType(spelling: base, site: written) }
            return substitution.flatMap { filled in
                filled.types[base]
                    .map { RustSitedType(spelling: MemberTypeNames.rustNormalized($0), site: filled.site) }
            }
        }
    }

    /// The trait instance that declares an associated type: the trait's origins where its name is read, none for a
    /// block's own trait (`rustLexicalTraitOrigins`), and its arguments other than bindings and constraints, as
    /// written at `site`, where `substitution` may fill its parameters. Two instances are the same when their
    /// arguments name the same types (`rustIsSameTraitInstance`), however they spell them.
    struct RustProjectionTrait {
        let origins: Set<RustTraitOrigin>
        let arguments: [String]
        let site: RustTypeSite
        var substitution: RustSubstitution?
    }

    /// Records each alias, and the associated types and supertraits of each trait a module declares, at its full path
    /// in each crate that includes its file. A trait in a block is not at its module's path, so what it declares says
    /// nothing about a trait of the same name there.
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
                rustTraitAssociatedTypes[trait, default: []].append(.init(file: file, declaration: associated))
            }
        }
        for declaration in facts?.traits ?? [] where declaration.block == nil {
            for location in locations {
                let trait = RustModules.Module(crate: location.crate, path: location.path + declaration.trait)
                rustTraitSupertraits[trait, default: []].append(.init(file: file, declaration: declaration))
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

    /// The declarations of a bare type name that a block around the reader binds, as `rustBlockTypeBinding` finds
    /// it: the block's own, or those its globs of analyzed modules bring in. They are empty when a glob of another
    /// crate may bring the name in, and nil when no block binds the name or a block imports it, so that the path's
    /// resolution decides. The reader shares the block's file and inline module.
    func rustBlockSizingDeclarations(
        named name: String, in module: RustModules.Module, reader: MemberScope
    ) -> [RustSizingDeclaration]? {
        guard let offset = reader.rustOffset else { return nil }
        let lookup = RustLookup(file: reader.path, inline: reader.rustInlineModule, offset: offset)
        switch rustBlockTypeBinding(name, in: module, lookup: lookup) {
        case let .declared(declarations, _):
            return declarations.map {
                RustSizingDeclaration(module: module, scope: reader.atRustOffset($0.offset), sizing: $0.sizing)
            }
        case let .globbed(globs, _):
            let owners = rustBlockGlobOwners(name, of: globs, in: module, file: reader.path) ?? []
            return owners.compactMap { rustSizingDeclaration(of: Self.nominalRustOwner($0), reader: reader) }
        case .imported, nil:
            return nil
        }
    }

    /// Whether the trait declares the associated type `name` `Sized`: false when it relaxes it with `?Sized` and no
    /// other bound implies `Sized`, and nil when the trait is unknown, declares no such type, or has a bound whose
    /// name may or may not mean a standard trait that implies `Sized`. The standard traits declare those in the
    /// table. `reader` gives the trait's scope its side.
    func rustAssociatedTypeIsSized(
        _ name: String, of origins: Set<RustTraitOrigin>, reader: MemberScope
    ) -> Bool? {
        guard origins.count == 1, let origin = origins.first else { return nil }
        switch origin {
        case let .standard(path):
            return Self.standardRustAssociatedTypes[path]?[name]
        case let .indexed(trait):
            let module = RustModules.Module(crate: trait.crate, path: Array(trait.path.dropLast()))
            let sized = Set(rustTraitAssociatedTypes[trait, default: []].filter { $0.declaration.name == name }.map {
                rustAssociatedTypeIsSized($0, in: module, reader: reader)
            })
            guard sized.count == 1, let only = sized.first else { return nil }
            return only
        default:
            return nil
        }
    }

    /// Whether the trait declares an associated type `name`, which the index or the table of standard traits says.
    func rustTraitDeclaresAssociatedType(_ name: String, of origins: Set<RustTraitOrigin>) -> Bool {
        guard origins.count == 1, let origin = origins.first else { return false }
        switch origin {
        case let .standard(path):
            return Self.standardRustAssociatedTypes[path]?[name] != nil
        case let .indexed(trait):
            return rustTraitAssociatedTypes[trait, default: []].contains { $0.declaration.name == name }
        default:
            return false
        }
    }

    /// Whether one declaration of an associated type makes it `Sized`: it is unless `?Sized` relaxes it, and then
    /// only a bound that implies `Sized` where the trait is declared proves it (`rustBoundProvesSized`). A module
    /// may declare its own `Copy` or `Clone`, which `str` may implement.
    private func rustAssociatedTypeIsSized(
        _ entry: RustTraitAssociatedTypeEntry, in module: RustModules.Module, reader: MemberScope
    ) -> Bool? {
        let declaration = entry.declaration
        guard declaration.relaxed else { return true }
        let scope = Self.rustDeclarationScope(
            file: entry.file, path: declaration.trait, offset: declaration.offset, reader: reader, index: rustIndex
        )
        return rustAnyBoundProvesSized(declaration.bounds, in: module, scope: scope)
    }

    /// Whether some bound in a list proves its subject `Sized`: true when one does, nil when none does but one may,
    /// and false otherwise.
    private func rustAnyBoundProvesSized(
        _ bounds: [String], in module: RustModules.Module, scope: MemberScope, search: inout RustSupertraitSearch
    ) -> Bool? {
        var unknown = false
        for bound in bounds {
            switch rustBoundProvesSized(bound, in: module, scope: scope, search: &search) {
            case true?: return true
            case nil: unknown = true
            case false?: break
            }
        }
        return unknown ? nil : false
    }

    private func rustAnyBoundProvesSized(
        _ bounds: [String],
        in module: RustModules.Module,
        scope: MemberScope
    ) -> Bool? {
        var search = RustSupertraitSearch()
        return rustAnyBoundProvesSized(bounds, in: module, scope: scope, search: &search)
    }

    /// What a proof that follows supertraits knows. A trait that many paths reach answers once, so the order of the
    /// bounds does not change what an acyclic hierarchy proves. Where the depth limit leaves a trait unknown, it does
    /// again on any path with no more depth left, so that answer is kept for a path that reads the trait at the same
    /// depth or a greater one, and only a shallower path reads it again, at most once for each depth. A cycle stops
    /// only the path it is on, and the unknown answers it gives the traits on that path below the trait it returns
    /// to are not kept for another path.
    private struct RustSupertraitSearch {
        /// The traits whose supertraits the proof is reading, from the first, each with its depth on the path.
        var path: [RustModules.Module: Int] = [:]
        /// Each trait's answer, once one that holds on any path is known.
        var known: [RustModules.Module: Bool?] = [:]
        /// The traits that the depth limit or the work cap left unknown, each with the depth it was read at.
        var limited: [RustModules.Module: Int] = [:]
        /// The traits whose unknown answers were not kept because a cycle stopped a path above them, which another
        /// path may read again.
        var repeated: Set<RustModules.Module> = []
        /// The depth of the shallowest trait on the path that a cycle returned to since the innermost trait being
        /// read began.
        var cycle = Int.max
        /// Whether the depth limit or the work cap stopped a path since the innermost trait being read began.
        var cut = false
        /// How many more times the proof may read a repeated trait again, which bounds its work in a cyclic
        /// hierarchy. An acyclic one has no repeated traits, and the proof reads each of its traits at most once for
        /// each depth.
        var remaining = 1024
    }

    /// The most traits a path of supertraits may follow.
    private static let rustSupertraitDepth = 64

    /// Whether a bound proves its subject `Sized`, where its trait's name resolves. A trait in the analysis answers
    /// as its supertraits do (`rustTraitImpliesSized`). A block around the bound may bind the name to its own trait
    /// instead, whose supertraits are not indexed, and the answer is then nil. Any other name proves nothing unless
    /// it may mean a standard trait that implies `Sized`, as `Clone` or `std::clone::Clone` may. Such a name is true
    /// for `Sized` or a standard trait that has it as a supertrait, false for any other standard trait, and nil when
    /// it may mean either, as when several traits, none, a glob of another crate or a dependency's item, which may
    /// re-export the standard one, may give it.
    func rustBoundProvesSized(_ bound: String, in module: RustModules.Module, scope: MemberScope) -> Bool? {
        rustAnyBoundProvesSized([bound], in: module, scope: scope)
    }

    private func rustBoundProvesSized(
        _ bound: String, in module: RustModules.Module, scope: MemberScope, search: inout RustSupertraitSearch
    ) -> Bool? {
        let name = Self.rustBoundTrait(bound)
        let origins = rustTraitOrigins(name, in: module, scope: scope)
        if origins.count == 1, case .indexed? = origins.first {
            // The index records a block's own trait at its module's path, as if it were the module's.
            guard case let .indexed(trait)? = rustLexicalTraitOrigins(origins, of: name, in: module, scope: scope).first
            else { return nil }
            return rustTraitImpliesSized(trait, reader: scope, search: &search)
        }
        guard RustModules.boundMayImplySized(bound) else { return false }
        guard origins.count == 1, let origin = origins.first else { return nil }
        switch origin {
        case let .standard(path):
            return path.count == 1 && path.first.map(RustModules.sizedTraits.contains) == true
        case .indexed, .dependency, .glob:
            return nil
        }
    }

    /// Whether a trait in the analysis implies `Sized`: true when one of its supertraits does, each resolved where the
    /// trait is declared, and false when none may. It is nil when a supertrait may or may not, when no declaration
    /// of the trait is known, a configuration may leave one out or its declarations disagree, and in a cycle of
    /// supertraits or past a long chain (`RustSupertraitSearch`).
    private func rustTraitImpliesSized(
        _ trait: RustModules.Module, reader: MemberScope, search: inout RustSupertraitSearch
    ) -> Bool? {
        if let known = search.known[trait] {
            return known
        }
        let depth = search.path.count
        if let cycle = search.path[trait] {
            search.cycle = min(search.cycle, cycle)
            return nil
        }
        let repeated = search.repeated.contains(trait)
        // With no more depth left than where the depth limit stopped a trait, it stops there again.
        guard depth < Self.rustSupertraitDepth, search.limited[trait].map({ depth < $0 }) ?? true,
              !repeated || search.remaining > 0
        else {
            search.cut = true
            return nil
        }
        if repeated {
            search.remaining -= 1
        }
        search.path[trait] = depth
        let (cycle, cut) = (search.cycle, search.cut)
        (search.cycle, search.cut) = (.max, false)
        let answer = rustSupertraitsImplySized(trait, reader: reader, search: &search)
        search.path[trait] = nil
        // A proof or a disproof holds on any path. An unknown answer does too, unless a cycle stopped a path above
        // this trait, or the depth limit stopped one, which it does again with no more depth left.
        if answer != nil || search.cycle >= depth && !search.cut {
            search.known[trait] = answer
        } else if search.cycle >= depth {
            search.limited[trait] = depth
        } else {
            search.repeated.insert(trait)
        }
        search.cycle = min(cycle, search.cycle)
        search.cut = cut || search.cut
        return answer
    }

    /// Whether the supertraits of each of a trait's declarations imply `Sized`, which they must all agree on.
    private func rustSupertraitsImplySized(
        _ trait: RustModules.Module, reader: MemberScope, search: inout RustSupertraitSearch
    ) -> Bool? {
        let module = RustModules.Module(crate: trait.crate, path: Array(trait.path.dropLast()))
        var answers: Set<Bool?> = []
        for entry in rustTraitSupertraits[trait] ?? [] {
            let declaration = entry.declaration
            guard let supertraits = declaration.supertraits else {
                answers.insert(nil)
                continue
            }
            let scope = Self.rustDeclarationScope(
                file: entry.file, path: declaration.trait, offset: declaration.offset, reader: reader, index: rustIndex
            )
            answers.insert(rustAnyBoundProvesSized(supertraits, in: module, scope: scope, search: &search))
        }
        guard answers.count == 1, let answer = answers.first else { return nil }
        return answer
    }

    /// The scope at `offset` in a file, in the trait that `path` names there by its inline modules and then its name.
    /// `reader` gives the scope its side.
    private static func rustDeclarationScope(
        file: String, path: [String], offset: Int, reader: MemberScope, index: RustModules.Index?
    ) -> MemberScope {
        MemberScope(
            rustPath: file,
            inlineModule: Array(path.dropLast()),
            side: reader.side,
            isTest: index?.isTest(file) ?? SourcePathRole.isTest(file)
        ).atRustOffset(offset)
    }

    /// The trait instance that declares the associated type a projection names. `<T as Trait>::Name` names it, as
    /// written where the projection is, with the substitution it carries there, or else as written at `site`.
    /// `P::Name` takes the one trait instance among the bounds on `P` that declares `Name`.
    func rustProjectionTrait(
        _ projection: RustSizingProjection, at site: RustTypeSite, bounds: [RustSizingBound]
    ) -> RustProjectionTrait? {
        if let trait = projection.trait {
            let written = projection.written ?? site
            return RustProjectionTrait(
                origins: rustLexicalTraitOrigins(trait, in: written.module, scope: written.scope),
                arguments: Self.rustTraitArguments(trait),
                site: written,
                substitution: projection.written == nil ? nil : projection.substitution
            )
        }
        var declaring: [RustProjectionTrait] = []
        for bound in bounds where bound.subject == projection.base {
            let trait = rustTraitInstance(of: bound)
            guard rustTraitDeclaresAssociatedType(projection.member, of: trait.origins),
                  !declaring.contains(where: { rustIsSameTraitInstance($0, trait) })
            else { continue }
            declaring.append(trait)
        }
        return declaring.count == 1 ? declaring.first : nil
    }

    /// The trait instance a bound names, resolved where the bound is written.
    func rustTraitInstance(of bound: RustSizingBound) -> RustProjectionTrait {
        RustProjectionTrait(
            origins: rustLexicalTraitOrigins(
                Self.rustBoundTrait(bound.bound), in: bound.site.module, scope: bound.site.scope
            ),
            arguments: Self.rustTraitArguments(bound.bound),
            site: bound.site
        )
    }

    /// Whether a bound's or a predicate's subject is a projection's owner: the same type where each is written, so
    /// that one module's `Subject<T>` is not another's. A parameter is the same only as the parameter of its name
    /// from the same binder, and `Self` is the caller's type on either side.
    func rustIsProjectionBase(_ subject: RustSitedType, _ base: RustSitedType) -> Bool {
        if subject.spelling == "Self" || base.spelling == "Self" {
            return subject.spelling == base.spelling
        }
        return rustSitedTypesAgree(subject, base)
    }

    /// Whether two trait instances are the same: the same trait (`rustIsSameTrait`), with arguments that name the
    /// same types where each is written (`rustSitedTypesAgree`). A spelling alone does not say, as two modules may
    /// each declare a `Key`, and a function's generic `Key` is neither, while `<T as Has>::Item` is the same over the
    /// same `T`.
    func rustIsSameTraitInstance(_ left: RustProjectionTrait, _ right: RustProjectionTrait) -> Bool {
        Self.rustIsSameTrait(left.origins, right.origins) && left.arguments.count == right.arguments.count
            && zip(left.arguments, right.arguments).allSatisfy { expected, actual in
                rustSitedTypesAgree(
                    RustSitedType(spelling: expected, site: left.site, substitution: left.substitution),
                    RustSitedType(spelling: actual, site: right.site, substitution: right.substitution)
                )
            }
    }

    /// Whether two names' origins are one trait. Only a trait whose origin is known is the same as another, so two
    /// whose names resolve to nothing, such as two traits a macro declares, are never the same.
    static func rustIsSameTrait(_ left: Set<RustTraitOrigin>, _ right: Set<RustTraitOrigin>) -> Bool {
        !left.isEmpty && left == right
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
        rustAssociatedArguments(in: bound).first { $0.name == member && $0.binds }?.value
    }

    /// The bounds a constraint such as `Walk<Stride: Clone + Send>` puts on its trait's associated type `member`.
    static func rustAssociatedConstraint(_ member: String, in bound: String) -> [String]? {
        rustAssociatedArguments(in: bound).first { $0.name == member && !$0.binds }.map {
            rustTypeList($0.value, separator: "+")
        }
    }

    /// The arguments of the trait a bound names, other than its bindings and constraints, such as `u8` in
    /// `Walk<u8, Stride = str>`.
    static func rustTraitArguments(_ bound: String) -> [String] {
        rustArguments(in: RustModules.pathSegments(rustBoundTrait(bound)).last ?? "").filter {
            rustAssociatedArgument($0) == nil
        }
    }

    /// A trait argument that binds an associated type, such as `Target = str`, or constrains it, such as
    /// `Item: Copy`.
    private struct RustAssociatedArgument {
        let name: String
        /// Whether the argument binds the type rather than constrains it.
        let binds: Bool
        /// The type the argument binds, or the bounds of its constraint.
        let value: String
    }

    private static func rustAssociatedArguments(in bound: String) -> [RustAssociatedArgument] {
        rustArguments(in: RustModules.pathSegments(bound).last ?? "").compactMap(rustAssociatedArgument)
    }

    /// The associated type an argument binds or constrains, or nil for any other argument, such as a type.
    private static func rustAssociatedArgument(_ argument: String) -> RustAssociatedArgument? {
        let syntax = RustTypeSpelling(argument)
        guard let split = syntax.topLevelOffsets().first(where: { index in
            syntax.matches("=", at: index) || syntax.matches(":", at: index) && !syntax.matches("::", at: index)
                && (index == 0 || !syntax.matches(":", at: index - 1))
        }) else { return nil }
        return RustAssociatedArgument(
            name: syntax.normalized(0 ..< split),
            binds: syntax.matches("=", at: split),
            value: syntax.normalized(split + 1 ..< syntax.count)
        )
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
