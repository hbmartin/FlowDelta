extension MemberTypeNames {
    func rustProjectedOwners(
        _ spelling: String, in module: RustModules.Module, lookup: RustLookup?, depth: Int
    ) -> Set<RustModules.Module>? {
        guard let projection = Self.rustProjection(spelling) else { return nil }
        let location = RustTypeLocation(module: module, lookup: lookup)
        return Set(projectedRustType(projection, at: location, depth: depth + 1, visiting: []).compactMap(\.owner))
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

    private struct RustTypeArgument: Hashable {
        let spelling: String
        let location: RustTypeLocation
        var bindings: [String: Self] = [:]
        var parameters: Set<String> = []

        func nested(_ spelling: String) -> Self {
            Self(spelling: spelling, location: location, bindings: bindings, parameters: parameters)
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

    /// The owners an argument names. `visiting` holds the arguments being resolved on the way here: a projection
    /// that leads back to one of them names an infinite type, and cutting it there also keeps a projection that
    /// names itself more than once from branching until the depth limit.
    private func scopedRustOwners(
        _ argument: RustTypeArgument, depth: Int, visiting: Set<RustTypeArgument>
    ) -> [ScopedRustOwner] {
        guard depth < 64, !visiting.contains(argument) else { return [] }
        let visiting = visiting.union([argument])
        if let bound = argument.bindings[RustModules.identifier(argument.spelling)] {
            return scopedRustOwners(bound, depth: depth + 1, visiting: visiting)
        }
        let location = argument.location
        if !argument.parameters.isEmpty, let head = RustModules.pathSegments(argument.spelling).first,
           argument.parameters.contains(RustModules.typeStem(head))
        {
            return []
        }
        if let projection = Self.rustProjection(argument.spelling) {
            return projectedRustType(
                projection, at: location, bindings: argument.bindings, depth: depth + 1, visiting: visiting
            )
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
        visiting: Set<RustTypeArgument>
    ) -> [ScopedRustOwner] {
        guard depth < 64, let index = rustIndex else { return [] }
        let argument = RustTypeArgument(spelling: projection.owner, location: location, bindings: bindings)
        let owners = scopedRustOwners(argument, depth: depth, visiting: visiting)
        let traits = rustOwners(projection.trait, in: location.module, lookup: location.lookup, depth: depth)
        guard owners.count == 1, traits.count == 1, let written = owners.first,
              let owner = written.owner, let trait = traits.first
        else { return [] }
        var match: RustTypeArgument?
        for located in rustAssociatedTypes[projection.member, default: []] {
            let file = located.file
            let entry = located.declaration
            for location in index.modules(at: file) {
                let context = RustModules.Module(crate: location.crate, path: location.path + entry.module)
                let local = RustLookup(file: file, inline: entry.module, offset: entry.offset)
                let source = RustTypeArgument(spelling: entry.owner, location: .init(module: context, lookup: local))
                let declaredOwners = scopedRustOwners(source, depth: depth, visiting: visiting)
                guard declaredOwners.count == 1, let declared = declaredOwners.first, let nominal = declared.owner,
                      Self.nominalRustOwner(nominal) == Self.nominalRustOwner(owner),
                      rustOwners(entry.trait, in: context, lookup: local, depth: depth) == [trait],
                      let bindings = rustProjectionBindings(
                          entry, declared: declared, written: written, depth: depth, visiting: visiting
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
        return match.map { scopedRustOwners($0, depth: depth, visiting: visiting) } ?? []
    }

    private func rustProjectionBindings(
        _ entry: RustModules.AssociatedType,
        declared: ScopedRustOwner,
        written: ScopedRustOwner,
        depth: Int,
        visiting: Set<RustTypeArgument>
    ) -> [String: RustTypeArgument]? {
        let parameters = declared.arguments
        let arguments = written.arguments
        guard parameters.count == arguments.count else { return nil }

        var bindings: [String: RustTypeArgument] = [:]
        for (parameter, actual) in zip(parameters, arguments) {
            let binder = RustModules.identifier(parameter.spelling)
            if entry.typeParameters.contains(binder) {
                if let previous = bindings[binder],
                   !sameRustArgument(previous, actual, depth: depth, visiting: visiting)
                {
                    return nil
                }
                bindings[binder] = actual
            } else if !sameRustArgument(parameter, actual, depth: depth, visiting: visiting) {
                return nil
            }
        }
        return bindings
    }

    private func sameRustArgument(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, visiting: Set<RustTypeArgument>
    ) -> Bool {
        let declared = scopedRustOwners(expected, depth: depth, visiting: visiting)
        let written = scopedRustOwners(actual, depth: depth, visiting: visiting)
        guard declared.count == 1, written.count == 1, let left = declared.first, let right = written.first
        else { return false }
        let nested = visiting.union([expected, actual])
        switch (left.owner, right.owner) {
        case let (left?, right?):
            guard Self.nominalRustOwner(left) == Self.nominalRustOwner(right) else { return false }
        case (nil, nil):
            if let same = sameStructuralRustArgument(left.source, right.source, depth: depth, visiting: nested) {
                return same
            }
            guard sameOpaqueRustHead(left.source, right.source) else { return false }
        default:
            return false
        }
        let parameters = left.arguments
        let arguments = right.arguments
        return parameters.count == arguments.count && zip(parameters, arguments).allSatisfy {
            sameRustArgument($0, $1, depth: depth + 1, visiting: nested)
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
    /// `nil` when neither has a shape. Any two lifetimes agree, since they never select an impl.
    private func sameStructuralRustArgument(
        _ expected: RustTypeArgument, _ actual: RustTypeArgument, depth: Int, visiting: Set<RustTypeArgument>
    ) -> Bool? {
        let declared = Self.rustTypeStructure(expected.spelling)
        let written = Self.rustTypeStructure(actual.spelling)
        guard declared != nil || written != nil else { return nil }
        func same(_ left: String, _ right: String) -> Bool {
            sameRustArgument(expected.nested(left), actual.nested(right), depth: depth + 1, visiting: visiting)
        }
        switch (declared, written) {
        case (.lifetime, .lifetime):
            return true
        case let (.indirect(left, leftPointee), .indirect(right, rightPointee)):
            return left == right && same(leftPointee, rightPointee)
        case let (.tuple(left), .tuple(right)):
            return left.count == right.count && zip(left, right).allSatisfy(same)
        case let (.slice(left), .slice(right)):
            return same(left, right)
        case let (.array(left, leftLength), .array(right, rightLength)):
            return leftLength == rightLength && same(left, right)
        default:
            return false
        }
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

    private static let standardRustTypes: [String: [String]] = [
        "String": ["std::string::String", "alloc::string::String"],
        "Vec": ["std::vec::Vec", "alloc::vec::Vec"],
        "Box": ["std::boxed::Box", "alloc::boxed::Box"],
        "Option": ["std::option::Option", "core::option::Option"],
        "Result": ["std::result::Result", "core::result::Result"]
    ]

    private static let rustPrimitives: Set<String> = [
        "bool", "char", "str", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
        "u8", "u16", "u32", "u64", "u128", "usize", "true", "false"
    ]

    private func sameOpaqueRustHead(_ lhs: RustTypeArgument, _ rhs: RustTypeArgument) -> Bool {
        guard let left = opaqueRustHead(lhs), let right = opaqueRustHead(rhs), left.path == right.path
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
        return (left.external && right.external)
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

    private func opaqueRustHead(_ argument: RustTypeArgument) -> OpaqueRustHead? {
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
        if let spellings = Self.standardRustTypes[leaf],
           path.count == 1 && !expanded.expanded && !expanded.absolute
           || standardRoot && spellings.contains(path.joined(separator: "::"))
        {
            return .init(path: [leaf], external: true, standard: true, bindings: [], globs: [])
        }
        // A complex non-path spelling keeps its whole spelling. A generic path keeps its constructor and
        // is compared recursively, so equal text cannot hide different indexed arguments.
        let external = !lexical && !localRoot && (expanded.absolute || expanded.expanded || standardRoot)
        return .init(path: path, external: external, standard: false, bindings: Set(bindings), globs: globs)
    }

    private static func rustArguments(in last: String) -> [String] {
        guard let open = last.firstIndex(of: "<"), open != last.startIndex, last.last == ">" else { return [] }
        return rustTypeList(String(last[last.index(after: open) ..< last.index(before: last.endIndex)]), separator: ",")
    }

    /// The items of a type list, split where `separator` appears outside any brackets.
    private static func rustTypeList(_ list: String, separator: String) -> [String] {
        let syntax = RustTypeSpelling(list)
        let separators = syntax.topLevelOffsets().filter { syntax.matches(separator, at: $0) }
        return zip([0] + separators.map { $0 + 1 }, separators + [syntax.count])
            .map { start, end in syntax.normalized(start ..< end) }.filter { !$0.isEmpty }
    }
}
