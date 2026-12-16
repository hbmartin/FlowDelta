extension MemberTypeNames {
    func rustProjectedOwners(
        _ spelling: String, in module: RustModules.Module, lookup: RustLookup?, depth: Int
    ) -> Set<RustModules.Module>? {
        guard let projection = Self.rustProjection(spelling) else { return nil }
        let location = RustTypeLocation(module: module, lookup: lookup)
        let search = RustProjectionSearch()
        let owners = projectedRustType(projection, at: location, depth: depth + 1, search: search)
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
        bindings: [String: String]
    ) -> Bool {
        let left = Self.rustArguments(in: RustModules.pathSegments(expected).last ?? "")
        let right = Self.rustArguments(in: RustModules.pathSegments(actual).last ?? "")
        guard left.count == right.count else { return false }
        let search = RustProjectionSearch(requiresKnownIdentity: true)
        return zip(left, right).allSatisfy { expected, actual in
            rustBoundTermAgrees(
                expected, actual, declared: declared, supplied: supplied, bindings: bindings, search: search
            )
        }
    }

    func rustBoundSubjectsAgree(
        _ expected: String,
        _ actual: String,
        declared: RustBoundScope,
        supplied: RustBoundScope,
        bindings: [String: String]
    ) -> Bool {
        if expected == "Self", actual == "Self" {
            return true
        }
        return rustBoundTermAgrees(
            expected,
            actual,
            declared: declared,
            supplied: supplied,
            bindings: bindings,
            search: RustProjectionSearch(requiresKnownIdentity: true)
        )
    }

    private func rustBoundTermAgrees(
        _ expected: String,
        _ actual: String,
        declared: RustBoundScope,
        supplied: RustBoundScope,
        bindings: [String: String],
        search: RustProjectionSearch
    ) -> Bool {
        var required = rustComparisonArgument(
            expected, in: declared.module, scope: declared.scope, parameters: declared.parameters
        )
        required.bindings = bindings.mapValues {
            rustComparisonArgument($0, in: supplied.module, scope: supplied.scope, parameters: supplied.parameters)
        }
        let available = rustComparisonArgument(
            actual, in: supplied.module, scope: supplied.scope, parameters: supplied.parameters
        )
        return sameRustArgument(required, available, depth: 0, search: search)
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

    private struct RustTypeLocation: Hashable {
        let module: RustModules.Module
        let lookup: RustLookup?
    }

    private struct RustTypeArgument {
        var spelling: String
        let location: RustTypeLocation
        var bindings: [String: Self] = [:]
        var parameters: Set<String> = []
        /// The reader's scope, where a trait the argument names resolves; an impl found by a projection has none.
        var scope: MemberScope?
        /// The item that declares `parameters`, which may be written at several locations; without one, the
        /// parameters are those of `location` alone.
        var binder: RustBinder?

        func nested(_ spelling: String) -> Self {
            var nested = self
            nested.spelling = spelling
            return nested
        }

        /// Whether a parameter of this argument's and one of the other's, of the same name, are the same parameter.
        func sharesParameters(with other: Self) -> Bool {
            binder == nil && other.binder == nil ? location == other.location : binder == other.binder
        }

        /// Whether a path in this argument's scope starts at a type parameter or a name the argument binds.
        func isParameterRooted(_ path: String) -> Bool {
            guard let first = RustModules.pathSegments(path).first, !path.hasPrefix("::") else { return false }
            return bindings[RustModules.typeStem(first)] != nil || parameters.contains(RustModules.typeStem(first))
        }
    }

    /// Keep the argument syntax and its lookup together when a projection returns a type from another impl.
    private struct ScopedRustOwner {
        let owner: RustModules.Module?
        let source: RustTypeArgument

        var arguments: [RustTypeArgument] {
            let last = owner?.path.last ?? RustModules.pathSegments(source.spelling).last
            return last.map { MemberTypeNames.rustArguments(in: $0).map(source.nested) } ?? []
        }
    }

    private struct RustArgumentKey: Hashable {
        let spelling: String
        let location: RustTypeLocation
        let parameters: Set<String>
        let substitutions: [String: Int]
    }

    /// One lookup owns its visit stack, completed results and work budget. Interning gives a bound argument a
    /// scalar identity even when multiple binders refer to it.
    private final class RustProjectionSearch {
        let requiresKnownIdentity: Bool
        private var keys: [RustArgumentKey: Int] = [:]
        var active: Set<Int> = []
        var completed: [Int: [ScopedRustOwner]] = [:]
        var backEdges = 0
        private var remaining = 4096
        private(set) var exhausted = false

        init(requiresKnownIdentity: Bool = false) {
            self.requiresKnownIdentity = requiresKnownIdentity
        }

        func step() -> Bool {
            guard remaining > 0 else {
                exhausted = true
                return false
            }
            remaining -= 1
            return true
        }

        func key(for argument: RustTypeArgument, depth: Int) -> Int? {
            guard depth < 64, step() else { return nil }
            if let bound = argument.bindings[RustModules.identifier(argument.spelling)] {
                return key(for: bound, depth: depth + 1)
            }
            let names = Set(argument.spelling.split {
                !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "#"
            }.map { RustModules.identifier(String($0)) })
            var substitutions: [String: Int] = [:]
            for name in names.intersection(argument.bindings.keys).sorted() {
                guard let bound = argument.bindings[name], let key = key(for: bound, depth: depth + 1)
                else { return nil }
                substitutions[name] = key
            }
            let key = RustArgumentKey(
                spelling: argument.spelling,
                location: argument.location,
                parameters: names.intersection(argument.parameters),
                substitutions: substitutions
            )
            if let interned = keys[key] {
                return interned
            }
            let next = keys.count
            keys[key] = next
            return next
        }
    }

    private func scopedRustOwners(
        _ argument: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> [ScopedRustOwner] {
        guard depth < 64, search.step() else { return [] }
        if let bound = argument.bindings[RustModules.identifier(argument.spelling)] {
            return scopedRustOwners(bound, depth: depth + 1, search: search)
        }
        let location = argument.location
        if !argument.parameters.isEmpty, let head = RustModules.pathSegments(argument.spelling).first,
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
            let result = projectedRustType(
                projection, at: location, bindings: argument.bindings, depth: depth + 1, search: search
            )
            search.active.remove(key)
            if backEdges == search.backEdges, !search.exhausted {
                search.completed[key] = result
            }
            return result
        }
        let owners = rustOwners(argument.spelling, in: location.module, lookup: location.lookup, depth: depth)
        return owners.isEmpty ? [.init(owner: nil, source: argument)] : owners.map {
            .init(owner: $0, source: argument)
        }
    }

    private func projectedRustType(
        _ projection: RustProjection,
        at location: RustTypeLocation,
        bindings: [String: RustTypeArgument] = [:],
        depth: Int,
        search: RustProjectionSearch
    ) -> [ScopedRustOwner] {
        guard depth < 64, search.step(), let index = rustIndex else { return [] }
        let argument = RustTypeArgument(spelling: projection.owner, location: location, bindings: bindings)
        let owners = scopedRustOwners(argument, depth: depth, search: search)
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
                      Self.nominalRustOwner(nominal) == Self.nominalRustOwner(owner),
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
        guard declared.count == 1, written.count == 1, let left = declared.first, let right = written.first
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
        if expected.parameters.contains(leftName) || actual.parameters.contains(rightName) {
            return leftName == rightName && expected.sharesParameters(with: actual)
                && expected.parameters.contains(leftName) && actual.parameters.contains(rightName)
        }
        let left = Self.rustTypeList(expected.spelling, separator: "=")
        let right = Self.rustTypeList(actual.spelling, separator: "=")
        if left.count > 1 || right.count > 1 {
            guard left.count == 2, right.count == 2, left[0] == right[0],
                  MemberReferences.isIdentifier(left[0]) else { return false }
            return sameRustArgument(expected.nested(left[1]), actual.nested(right[1]), depth: depth + 1, search: search)
        }
        if sameRustParameterPath(expected, actual, depth: depth, search: search)
            || sameRustParameterProjection(expected, actual, depth: depth, search: search)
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

    /// Whether projections such as `<I as Iterator>::Item`, one with an owner rooted like such a path, take the same
    /// member of one trait, with agreeing arguments, from agreeing owners.
    private func sameRustParameterProjection(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, search: RustProjectionSearch
    ) -> Bool {
        guard let left = Self.rustProjection(expected.spelling), let right = Self.rustProjection(actual.spelling),
              let leftScope = expected.scope, let rightScope = actual.scope, left.member == right.member,
              expected.isParameterRooted(left.owner) || actual.isParameterRooted(right.owner)
        else { return false }
        let leftTrait = RustModules.pathSegments(left.trait).last ?? ""
        let rightTrait = RustModules.pathSegments(right.trait).last ?? ""
        let leftTerms = [left.owner] + Self.rustArguments(in: leftTrait)
        let rightTerms = [right.owner] + Self.rustArguments(in: rightTrait)
        let traits = rustTraitOrigins(left.trait, in: expected.location.module, scope: leftScope)
        let rightTraits = rustTraitOrigins(right.trait, in: actual.location.module, scope: rightScope)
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
            guard let leftCount = rustArrayLength(leftLength, at: expected.location),
                  let rightCount = rustArrayLength(rightLength, at: actual.location)
            else { return false }
            return leftCount == rightCount && same(left, right)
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
            (path.absolute ? "::" : "") + prefix.joined(separator: "::"), in: location.module, lookup: lookup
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
        let qualified = path.count > 1 && isUnanalyzedRustCrate(root, absolute: expanded.absolute, in: location.module)
        let external = !lexical && !localRoot
            && (standardRoot || (requiresKnownIdentity ? qualified : expanded.absolute || expanded.expanded))
        return .init(path: path, external: external, standard: false, bindings: Set(bindings), globs: globs)
    }
}
