extension MemberTypeNames {
    func rustProjectedOwners(
        _ spelling: String, in module: RustModules.Module, lookup: RustLookup?, depth: Int
    ) -> Set<RustModules.Module>? {
        guard let projection = Self.rustProjection(spelling) else { return nil }
        let written = RustTypeArgument(spelling: spelling, location: .init(module: module, lookup: lookup))
        let search = RustProjectionSearch()
        let owners = projectedRustType(projection, of: written, depth: depth + 1, search: search)
        return search.exhausted ? [] : Set(owners.compactMap(\.owner))
    }

    func rustConcreteArgumentsAgree(
        _ expected: String,
        _ actual: String,
        in left: RustModules.Module,
        _ leftScope: MemberScope,
        and right: RustModules.Module,
        _ rightScope: MemberScope,
        requiresKnownIdentity: Bool = false
    ) -> Bool {
        sameRustArgument(
            rustComparisonArgument(expected, in: left, scope: leftScope),
            rustComparisonArgument(actual, in: right, scope: rightScope),
            depth: 0,
            search: RustProjectionSearch(requiresKnownIdentity: requiresKnownIdentity)
        )
    }

    private func rustComparisonArgument(
        _ spelling: String, in module: RustModules.Module, scope: MemberScope, parameters: Set<String> = []
    ) -> RustTypeArgument {
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        return .init(
            spelling: spelling, location: .init(module: module, lookup: lookup), parameters: parameters, scope: scope
        )
    }

    /// Whether two types name the same type, each read at its own site, with known identity. A generic parameter of
    /// a site is the same type only as the parameter of its name that the same item declares, never a type of its
    /// name, and a parameter that a substitution fills reads as the type the caller fills it with.
    func rustSitedTypesAgree(_ expected: RustSitedType, _ actual: RustSitedType) -> Bool {
        sameRustArgument(
            rustSitedArgument(expected.spelling, at: expected.site, filling: expected.substitution),
            rustSitedArgument(actual.spelling, at: actual.site, filling: actual.substitution),
            depth: 0,
            search: RustProjectionSearch(requiresKnownIdentity: true)
        )
    }

    private func rustSitedArgument(
        _ spelling: String, at site: RustTypeSite, filling substitution: RustSubstitution?
    ) -> RustTypeArgument {
        var argument = rustComparisonArgument(spelling, in: site.module, scope: site.scope, parameters: site.parameters)
        argument.binder = site.binder
        argument.bindings = substitution.map { filled in
            filled.types.mapValues { rustSitedArgument($0, at: filled.site, filling: nil) }
        } ?? [:]
        return argument
    }

    func rustBoundArgumentsAgree(
        _ expected: String,
        _ actual: String,
        declared: RustBoundScope,
        supplied: RustBoundScope,
        filling: RustSubstitution
    ) -> Bool {
        let left = Self.rustArguments(in: RustModules.pathSegments(expected).last ?? "")
        let right = Self.rustArguments(in: RustModules.pathSegments(actual).last ?? "")
        guard left.count == right.count else { return false }
        let search = RustProjectionSearch(requiresKnownIdentity: true)
        return zip(left, right).allSatisfy { expected, actual in
            rustBoundTermAgrees(
                expected, actual, declared: declared, supplied: supplied, filling: filling, search: search
            )
        }
    }

    func rustBoundSubjectsAgree(
        _ expected: String,
        _ actual: String,
        declared: RustBoundScope,
        supplied: RustBoundScope,
        filling: RustSubstitution
    ) -> Bool {
        if expected == "Self", actual == "Self" {
            return true
        }
        return rustBoundTermAgrees(
            expected,
            actual,
            declared: declared,
            supplied: supplied,
            filling: filling,
            search: RustProjectionSearch(requiresKnownIdentity: true)
        )
    }

    /// Whether a candidate's bound term, which the call's substitution fills, names the caller's term. The caller's
    /// types that fill the candidate's parameters are read where its impl writes them.
    private func rustBoundTermAgrees(
        _ expected: String,
        _ actual: String,
        declared: RustBoundScope,
        supplied: RustBoundScope,
        filling: RustSubstitution,
        search: RustProjectionSearch
    ) -> Bool {
        sameRustArgument(
            rustSitedArgument(expected, at: declared.site, filling: filling),
            rustSitedArgument(actual, at: supplied.site, filling: nil),
            depth: 0,
            search: search
        )
    }

    private struct RustProjection {
        let owner: String
        let trait: String
        let member: String
    }

    private static func rustProjection(_ written: String) -> RustProjection? {
        let syntax = RustTypeSpelling(written)
        guard written.hasPrefix("<"),
              let split = syntax.topLevelOffsets().first(where: { syntax.matches("::", at: $0) }),
              let qualified = RustModules.qualifiedTrait(in: syntax.text(0 ..< split))
        else { return nil }
        let member = syntax.normalized(split + 2 ..< syntax.count)
        guard MemberReferences.isIdentifier(member) else { return nil }
        return RustProjection(owner: qualified.owner, trait: qualified.trait, member: member)
    }

    private func scopedRustOwners(
        _ argument: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> [ScopedRustOwner] {
        guard depth < 64, search.step() else { return [] }
        if let bound = argument.bindings[RustModules.identifier(argument.spelling)] {
            return scopedRustOwners(bound, depth: depth + 1, search: search)
        }
        let location = argument.location
        // A path rooted in a generic names no item, but `::std::vec::Vec` is absolute whatever generic is named `std`.
        if !argument.parameters.isEmpty, !argument.spelling.hasPrefix("::"),
           let head = RustModules.pathSegments(argument.spelling).first,
           argument.parameters.contains(RustModules.typeStem(head))
        {
            return []
        }
        if let projection = Self.rustProjection(argument.spelling) {
            guard let key = search.key(for: argument, depth: 0) else { return [] }
            if let result = search.completed[key] {
                return result
            }
            guard search.active.insert(key).inserted else {
                search.backEdges += 1
                return []
            }
            let backEdges = search.backEdges
            let result = projectedRustType(projection, of: argument, depth: depth + 1, search: search)
            search.active.remove(key)
            if backEdges == search.backEdges, !search.exhausted {
                search.completed[key] = result
            }
            return result
        }
        let owners = rustOwners(argument.spelling, in: location.module, lookup: location.lookup, depth: depth)
        let block = rustDeclaringBlock(of: argument)
        return owners.isEmpty ? [.init(owner: nil, source: argument, block: block)] : owners.map {
            .init(owner: $0, source: argument, block: block)
        }
    }

    /// The block around the reader whose own item a bare type name names, which is then no type of the module's.
    private func rustDeclaringBlock(of argument: RustTypeArgument) -> RustDeclaringBlock? {
        guard let lookup = argument.location.lookup, let name = Self.rustBareTypeName(argument.spelling),
              case let .declared(_, block)? = rustBlockTypeBinding(name, in: argument.location.module, lookup: lookup)
        else { return nil }
        return RustDeclaringBlock(file: lookup.file, range: block)
    }

    /// The type that an impl gives the member a projection names, where `projected` is the projection as written.
    /// Its owner keeps the generics, binder and substitution of where it is written, so `<Key as Has>::Item` over a
    /// generic `Key` is no member of a struct `Key`.
    private func projectedRustType(
        _ projection: RustProjection, of projected: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> [ScopedRustOwner] {
        guard depth < 64, search.step(), let index = rustIndex else { return [] }
        let location = projected.location
        let owners = scopedRustOwners(projected.nested(projection.owner), depth: depth, search: search)
        let traits = rustOwners(projection.trait, in: location.module, lookup: location.lookup, depth: depth)
        guard owners.count == 1, traits.count == 1, let written = owners.first,
              let owner = written.owner, let trait = traits.first
        else { return [] }
        var match: RustTypeArgument?
        for located in rustAssociatedTypes[projection.member, default: []] {
            let file = located.file
            let entry = located.declaration
            for location in index.modules(at: file).sorted(by: { ($0.crate, $0.path.joined(separator: "::")) <
                    ($1.crate, $1.path.joined(separator: "::"))
            }) {
                guard search.step() else { return [] }
                let context = RustModules.Module(crate: location.crate, path: location.path + entry.module)
                let local = RustLookup(file: file, inline: entry.module, offset: entry.offset)
                let source = RustTypeArgument(spelling: entry.owner, location: .init(module: context, lookup: local))
                let declaredOwners = scopedRustOwners(source, depth: depth, search: search)
                guard declaredOwners.count == 1, let declared = declaredOwners.first, let nominal = declared.owner,
                      Self.nominalRustOwner(nominal) == Self.nominalRustOwner(owner), declared.block == written.block,
                      rustOwners(entry.trait, in: context, lookup: local, depth: depth) == [trait],
                      let bindings = rustProjectionBindings(
                          entry, declared: declared, written: written, depth: depth, search: search
                      )
                else { continue }
                guard match == nil else { return [] }
                match = .init(
                    spelling: entry.target,
                    location: source.location,
                    bindings: bindings,
                    parameters: entry.typeParameters
                )
            }
        }
        return match.map { scopedRustOwners($0, depth: depth, search: search) } ?? []
    }

    private func rustProjectionBindings(
        _ entry: RustModules.AssociatedType,
        declared: ScopedRustOwner,
        written: ScopedRustOwner,
        depth: Int,
        search: RustProjectionSearch
    ) -> [String: RustTypeArgument]? {
        let parameters = declared.arguments
        let arguments = written.arguments
        guard parameters.count == arguments.count else { return nil }

        var bindings: [String: RustTypeArgument] = [:]
        for (parameter, actual) in zip(parameters, arguments) {
            let binder = RustModules.identifier(parameter.spelling)
            if entry.typeParameters.contains(binder) {
                if let previous = bindings[binder],
                   !sameRustArgument(previous, actual, depth: depth, search: search)
                {
                    return nil
                }
                bindings[binder] = actual
            } else if !sameRustArgument(parameter, actual, depth: depth, search: search) {
                return nil
            }
        }
        return bindings
    }

    private func sameRustArgument(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> Bool {
        if search.requiresKnownIdentity {
            guard depth < 64, search.step() else { return false }
            if let compared = compareRustBoundArgument(expected, actual, depth: depth, search: search) {
                return compared
            }
        }
        let declared = scopedRustOwners(expected, depth: depth, search: search)
        let written = scopedRustOwners(actual, depth: depth, search: search)
        // A block's own type is the same only as itself, never the module's type at the path the index records it at.
        guard declared.count == 1, written.count == 1, let left = declared.first, let right = written.first,
              left.block == right.block
        else { return false }
        switch (left.owner, right.owner) {
        case let (left?, right?):
            guard Self.nominalRustOwner(left) == Self.nominalRustOwner(right) else { return false }
        case (nil, nil):
            if let same = sameStructuralRustArgument(left.source, right.source, depth: depth, search: search) {
                return same
            }
            guard sameOpaqueRustHead(left.source, right.source, requiresKnownIdentity: search.requiresKnownIdentity)
            else { return false }
        default:
            return false
        }
        let parameters = left.arguments
        let arguments = right.arguments
        return parameters.count == arguments.count && zip(parameters, arguments).allSatisfy {
            sameRustArgument($0, $1, depth: depth + 1, search: search)
        }
    }

    private func compareRustBoundArgument(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> Bool? {
        let leftName = RustModules.identifier(expected.spelling)
        let rightName = RustModules.identifier(actual.spelling)
        if let substitution = expected.bindings[leftName] {
            return sameRustArgument(substitution, actual, depth: depth + 1, search: search)
        }
        if let substitution = actual.bindings[rightName] {
            return sameRustArgument(expected, substitution, depth: depth + 1, search: search)
        }
        if let same = expected.sameParameter(leftName, as: rightName, of: actual) {
            return same
        }
        let left = Self.rustTypeList(expected.spelling, separator: "=")
        let right = Self.rustTypeList(actual.spelling, separator: "=")
        if left.count > 1 || right.count > 1 {
            guard left.count == 2, right.count == 2, left[0] == right[0],
                  MemberReferences.isIdentifier(left[0]) else { return false }
            return sameRustArgument(expected.nested(left[1]), actual.nested(right[1]), depth: depth + 1, search: search)
        }
        if sameRustParameterPath(expected, actual, depth: depth, search: search)
            || sameRustProjection(expected, actual, depth: depth, search: search)
        {
            return true
        }
        return nil
    }

    /// Whether paths such as `I::Item`, rooted in a type parameter or a name their side binds, have members of the
    /// same names with agreeing arguments, through agreeing roots. Nothing else resolves a type through such a root.
    private func sameRustParameterPath(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> Bool {
        let left = RustModules.pathSegments(expected.spelling)
        let right = RustModules.pathSegments(actual.spelling)
        guard left.count > 1, expected.isParameterRooted(expected.spelling), actual.isParameterRooted(actual.spelling),
              left.dropFirst().map(RustModules.typeStem) == right.dropFirst().map(RustModules.typeStem)
        else { return false }
        let leftArguments = left.dropFirst().map(Self.rustArguments(in:))
        let rightArguments = right.dropFirst().map(Self.rustArguments(in:))
        return leftArguments.map(\.count) == rightArguments.map(\.count)
            && zip([left[0]] + leftArguments.joined(), [right[0]] + rightArguments.joined()).allSatisfy {
                sameRustArgument(expected.nested($0), actual.nested($1), depth: depth + 1, search: search)
            }
    }

    /// Whether projections such as `<I as Iterator>::Item` take the same member of one trait, with agreeing
    /// arguments, from agreeing owners. This holds whatever the owners are, as for `<Subject<T> as Has>::Item` over a
    /// struct that only a where clause says implements `Has`, so it decides before an impl normalizes either side.
    /// A block's own trait has no identity here (`rustLexicalTraitOrigins`), so its projection is no other's.
    private func sameRustProjection(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> Bool {
        guard let left = Self.rustProjection(expected.spelling), let right = Self.rustProjection(actual.spelling),
              let leftScope = expected.scope, let rightScope = actual.scope, left.member == right.member
        else { return false }
        let leftTrait = RustModules.pathSegments(left.trait).last ?? ""
        let rightTrait = RustModules.pathSegments(right.trait).last ?? ""
        let leftTerms = [left.owner] + Self.rustArguments(in: leftTrait)
        let rightTerms = [right.owner] + Self.rustArguments(in: rightTrait)
        let traits = rustLexicalTraitOrigins(left.trait, in: expected.location.module, scope: leftScope)
        let rightTraits = rustLexicalTraitOrigins(right.trait, in: actual.location.module, scope: rightScope)
        // A parenthesized `Fn(A) -> B` trait has arguments this does not compare.
        guard traits.count == 1, traits == rightTraits, leftTerms.count == rightTerms.count,
              ![leftTrait, rightTrait].contains(where: { RustModules.typeStem($0).contains("(") })
        else { return false }
        return zip(leftTerms, rightTerms).allSatisfy {
            sameRustArgument(expected.nested($0), actual.nested($1), depth: depth + 1, search: search)
        }
    }

    /// The shape of a type no path names: a reference or pointer, a tuple, a slice, an array, or a lifetime.
    private enum RustTypeStructure {
        case indirect([String], pointee: String)
        case tuple([String])
        case slice(String)
        case array(String, length: String)
        case lifetime
    }

    /// Whether two arguments with the same shape name the same type, element by element in their own scopes, or
    /// `nil` when neither has a shape. Lifetimes never select an impl, so any two agree, except that a bound that
    /// requires `'static` is met only by one that supplies `'static`.
    private func sameStructuralRustArgument(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> Bool? {
        let declared = Self.rustTypeStructure(expected.spelling)
        let written = Self.rustTypeStructure(actual.spelling)
        guard declared != nil || written != nil else { return nil }
        func same(_ left: String, _ right: String) -> Bool {
            sameRustArgument(expected.nested(left), actual.nested(right), depth: depth + 1, search: search)
        }
        switch (declared, written) {
        case (.lifetime, .lifetime):
            return !search.requiresKnownIdentity || expected.spelling != "'static" || actual.spelling == "'static"
        case let (.indirect(left, leftPointee), .indirect(right, rightPointee)):
            return left == right && same(leftPointee, rightPointee)
        case let (.tuple(left), .tuple(right)):
            return left.count == right.count && zip(left, right).allSatisfy(same)
        case let (.slice(left), .slice(right)):
            return same(left, right)
        case let (.array(left, leftLength), .array(right, rightLength)):
            return sameRustArrayLength(expected.nested(leftLength), actual.nested(rightLength), depth: depth + 1)
                && same(left, right)
        default:
            return false
        }
    }

    private enum RustArrayLength: Equatable {
        case literal(UInt64)
        case constant(file: String, offset: Int)

        init(_ constant: RustModules.ArrayLengthConstant, file: String) {
            self = constant.literal.map(Self.literal) ?? .constant(file: file, offset: constant.offset)
        }
    }

    /// Whether two array lengths are the same: a const generic as a substitution fills it, or as the parameter of its
    /// name that the same item declares, and otherwise the same value of a literal or constant item.
    private func sameRustArrayLength(_ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int) -> Bool {
        guard depth < 64 else { return false }
        let leftName = RustModules.identifier(expected.spelling)
        let rightName = RustModules.identifier(actual.spelling)
        if let filled = expected.bindings[leftName] {
            return sameRustArrayLength(filled, actual, depth: depth + 1)
        }
        if let filled = actual.bindings[rightName] {
            return sameRustArrayLength(expected, filled, depth: depth + 1)
        }
        if let same = expected.sameParameter(leftName, as: rightName, of: actual) {
            return same
        }
        guard let left = rustArrayLength(expected.spelling, at: expected.location),
              let right = rustArrayLength(actual.spelling, at: actual.location)
        else { return false }
        return left == right
    }

    private func rustArrayLength(_ spelling: String, at location: RustTypeLocation) -> RustArrayLength? {
        if let literal = RustModules.arrayLengthLiteral(spelling) {
            return .literal(literal)
        }
        let segments = RustModules.pathSegments(spelling).map(RustModules.identifier)
        guard let first = segments.first, segments.allSatisfy(MemberReferences.isIdentifier),
              let index = rustIndex
        else { return nil }
        let absolute = spelling.hasPrefix("::")
        let lookup = location.lookup
        if !absolute, segments.count == 1, let lookup {
            let locals = rustArrayLengths[lookup.file, default: []].filter {
                $0.path == lookup.inline + [first] && $0.scope?.contains(lookup.offset) == true
            }
            if let local = locals.min(by: { ($0.scope?.count ?? .max) < ($1.scope?.count ?? .max) }) {
                guard locals.filter({ $0.scope == local.scope }).count == 1 else { return nil }
                return .init(local, file: lookup.file)
            }
        }
        let imports = lookup.map(visibleRustImports) ?? []
        guard let path = RustModules.expandImports(segments, imports: imports, absolute: absolute, qualifier: false),
              let name = path.path.last
        else { return nil }
        let prefix = path.path.dropLast()
        let parents = prefix.isEmpty && !path.absolute ? [location.module] : rustOwners(
            (path.absolute ? "::" : "") + prefix.joined(separator: "::"),
            in: location.module,
            lookup: lookup,
            externCrate: path.externCrate
        )
        let matches = Set(parents.flatMap { parent in
            index.arrayLengths[.init(crate: parent.crate, path: parent.path + [name]), default: []]
        })
        guard matches.count == 1, let match = matches.first else { return nil }
        return .init(match.entry, file: match.file)
    }

    private static func rustTypeStructure(_ spelling: String) -> RustTypeStructure? {
        let indirections = RustModules.receiverIndirections(spelling)
        if !indirections.isEmpty {
            return .indirect(indirections, pointee: RustModules.receiverPointee(spelling))
        }
        let syntax = RustTypeSpelling(spelling)
        let text = syntax.normalized(0 ..< syntax.count)
        if text.hasPrefix("'"), text.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
            return .lifetime
        }
        guard let open = text.first, let close = text.last, open == "(" && close == ")" || open == "[" && close == "]",
              RustTypeSpelling(text).topLevelOffsets() == [0]
        else { return nil }
        let inner = String(text.dropFirst().dropLast())
        if open == "(" {
            let elements = rustTypeList(inner, separator: ",")
            // `(T)` only groups `T`, unlike the one-element tuple `(T,)`, and keeps comparing as written.
            return elements.count == 1 && !inner.hasSuffix(",") ? nil : .tuple(elements)
        }
        let parts = rustTypeList(inner, separator: ";")
        guard let element = parts.first, parts.count <= 2 else { return nil }
        return parts.count == 2 ? .array(element, length: parts[1]) : .slice(element)
    }

    private static let rustPrimitives: Set<String> = [
        "bool", "char", "str", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize", "true", "false"
    ]

    private func sameOpaqueRustHead(
        _ lhs: RustTypeArgument, _ rhs: RustTypeArgument, requiresKnownIdentity: Bool
    ) -> Bool {
        guard let left = opaqueRustHead(lhs, requiresKnownIdentity: requiresKnownIdentity),
              let right = opaqueRustHead(rhs, requiresKnownIdentity: requiresKnownIdentity), left.path == right.path
        else { return false }
        if left.standard || right.standard {
            return left.standard && right.standard
        }
        if left.path.count == 1, let name = left.path.first,
           Self.rustPrimitives.contains(name) || name.first?.isNumber == true
        {
            return true
        }
        guard lhs.location.module.crate == rhs.location.module.crate else { return false }
        // A `crate::` path names one item from any module of its crate; another local path, from one module's imports.
        return (left.external && right.external) || (requiresKnownIdentity && left.path.first == "crate")
            || (left.external == right.external && lhs.location.module == rhs.location.module
                && left.bindings == right.bindings && left.globs == right.globs)
    }

    private struct OpaqueRustHead {
        let path: [String]
        let external: Bool
        let standard: Bool
        let bindings: Set<RustModules.Import>
        let globs: Set<RustModules.Glob>
    }

    private func opaqueRustHead(_ argument: RustTypeArgument, requiresKnownIdentity: Bool) -> OpaqueRustHead? {
        let segments = RustModules.pathSegments(argument.spelling)
        guard let first = segments.first, let last = segments.last,
              segments.dropLast().allSatisfy({ !$0.contains("<") })
        else { return nil }
        let stem = RustModules.typeStem(last)
        // Only a final generic constructor has arguments we can compare independently.
        guard stem == last || last.hasSuffix(">") && MemberReferences.isIdentifier(stem) else { return nil }
        let head = RustModules.typeStem(first)
        let location = argument.location
        let imports = location.lookup.map(visibleRustImports) ?? []
        let matching = imports.filter { $0.local == head && $0.local != location.lookup?.skipping }
        let closest = matching.map { $0.scope?.count ?? Int.max }.min()
        let bindings = matching.filter { ($0.scope?.count ?? Int.max) == closest }
        guard bindings.count <= 1,
              let expanded = RustModules.expandImports(
                  segments.dropLast() + [stem],
                  imports: imports,
                  absolute: argument.spelling.hasPrefix("::"),
                  qualifier: false
              )
        else { return nil }

        let path = expanded.path
        let globs = Set(location.lookup.map(visibleRustGlobs) ?? [])
        guard let root = path.first, let leaf = path.last else { return nil }
        let lexical = ["crate", "self", "super", "Self"].contains(root)
        let localRoot = !expanded.absolute && !lexical && path.count > 1
            && hasRustLocalOwner(root, in: location.module)
        let standardRoot = !localRoot && ["std", "core", "alloc"].contains(root)
        // A bare name is the prelude's type unless something in scope, such as a block's alias or a glob of
        // `std::io`, may give it another meaning.
        if let spellings = Self.standardRustTypes[leaf],
           path.count == 1 && !expanded.expanded && !expanded.absolute
           && location.lookup.map({ rustPreludeTypeIsRebound(leaf, in: location.module, lookup: $0) }) != true
           || standardRoot && spellings.contains(path.joined(separator: "::"))
        {
            return .init(path: [leaf], external: true, standard: true, bindings: [], globs: [])
        }
        // A glob of a standard module that declares its own type of that name brings in that type by its path.
        if path.count == 1, !expanded.expanded, !expanded.absolute,
           let standard = location.lookup.flatMap({ rustStandardGlobTypePath(leaf, in: location.module, lookup: $0) })
        {
            return .init(path: standard, external: true, standard: false, bindings: [], globs: [])
        }
        // A complex non-path spelling keeps its whole spelling. A generic path keeps its constructor and
        // is compared recursively, so equal text cannot hide different indexed arguments.
        let qualified = path.count > 1 && isUnanalyzedRustCrate(expanded, in: location.module)
        let external = !lexical && !localRoot
            && (standardRoot || (requiresKnownIdentity ? qualified : expanded.absolute || expanded.expanded))
        return .init(path: path, external: external, standard: false, bindings: Set(bindings), globs: globs)
    }
}
