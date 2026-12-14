extension MemberTypeNames {
    private struct RustLookup: Hashable {
        let file: String
        let inline: [String]
        let offset: Int
        var skipping: String?
    }

    private enum RustVisit: Hashable {
        case child(RustModules.Module)
        case binding(RustModules.Module, String, RustModules.Import)
        case glob(RustModules.Module, String, RustModules.Glob)
    }

    func rustTypeOrigins(
        _ spelling: String, in module: RustModules.Module, from scope: MemberScope, includingTests: Bool? = nil
    )
        -> Set<RustModules.Module>
    {
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        return rustOwners(RustModules.receiverPointee(spelling), in: module, lookup: lookup)
            .filter { hasRustType($0, includingTests: includingTests ?? scope.isTest) }
    }

    package func rustQualifiedOwners(
        _ spelling: String, in module: RustModules.Module, scope: MemberScope
    ) -> Set<RustModules.Module> {
        rustOwners(spelling, in: module, lookup: RustLookup(
            file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1
        ))
    }

    package func rustEffectiveReceiver(
        _ signature: RustModules.CallableSignature, owner: String, modules: Set<RustModules.Module>, scope: MemberScope
    ) -> [String]? {
        if let prefix = signature.receiverIndirections {
            return prefix + RustModules.receiverIndirections(owner)
        }
        guard let explicit = signature.explicitReceiver else { return nil }
        let actual = RustModules.receiverIndirections(explicit)
        let pointee = RustModules.receiverPointee(explicit)
        let implementing = RustModules.receiverPointee(owner)
        guard actual.allSatisfy({ $0 == "&" || $0 == "&mut" }),
              actual.count >= RustModules.receiverIndirections(owner).count
        else { return nil }
        if pointee == implementing {
            return actual
        }
        guard !modules.isEmpty, modules.allSatisfy({ module in
            let declared = rustQualifiedOwners(implementing, in: module, scope: scope)
            return declared.count == 1 && declared == rustQualifiedOwners(pointee, in: module, scope: scope)
        }) else { return nil }
        return actual
    }

    package func rustTraitOrigins(
        _ trait: String, in module: RustModules.Module, scope: MemberScope
    ) -> Set<RustModules.Module> {
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        return rustTraitOrigins(trait, in: module, lookup: lookup)
    }

    package func rustTraitIsVisible(
        _ origins: Set<RustModules.Module>, in module: RustModules.Module, scope: MemberScope
    ) -> Bool {
        guard !origins.isEmpty else { return false }
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        let imports = visibleRustImports(lookup)
        let names = Set(origins.compactMap(\.path.last)).union(imports.map(\.local))
        if rustTraitIsNamed(origins, by: names, in: module, lookup: lookup) {
            return true
        }
        let anonymous = rustAnonymousImports[lookup.file] ?? rustIndex?.declarations[lookup.file]?
            .anonymousImports ?? []
        if anonymous.contains(where: { binding in
            binding.module == lookup.inline && (binding.scope?.contains(lookup.offset) ?? true)
                && rustAnonymousTrait(binding, in: module, file: lookup.file).isSubsetOfTrait(origins)
        }) {
            return true
        }
        return rustGlobExposesTrait(origins, in: module, lookup: lookup)
    }

    private func rustTraitIsNamed(
        _ origins: Set<RustModules.Module>, by names: Set<String>, in module: RustModules.Module, lookup: RustLookup
    ) -> Bool {
        names.contains { rustTraitOrigins($0, in: module, lookup: lookup).isSubsetOfTrait(origins) }
    }

    private func rustAnonymousTrait(_ binding: RustModules.Import, in module: RustModules.Module, file: String)
        -> Set<RustModules.Module>
    {
        let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
        return rustTraitOrigins(written, in: module, lookup: rustImportLookup(binding, file: file))
    }

    private func rustGlobExposesTrait(
        _ origins: Set<RustModules.Module>, in module: RustModules.Module, lookup: RustLookup
    ) -> Bool {
        guard let index = rustIndex else { return false }
        var pending = visibleRustGlobs(lookup).flatMap { glob in
            rustGlobModules(.init(file: lookup.file, entry: glob), in: module, visiting: [])
        }
        var visited: Set<RustModules.Module> = []
        var names: Set<String> = []
        while let source = pending.popLast() {
            guard visited.insert(source).inserted else { continue }
            if index.anonymousExports[source, default: []].contains(where: {
                rustAnonymousTrait($0.entry, in: source, file: $0.file).isSubsetOfTrait(origins)
            }) {
                return true
            }
            names.formUnion(index.exports[source, default: []].map(\.entry.local))
            pending.append(contentsOf: index.exportGlobs[source, default: []].flatMap {
                rustGlobModules($0, in: source, visiting: [])
            })
        }
        return rustTraitIsNamed(origins, by: names, in: module, lookup: lookup)
    }

    private func rustTraitOrigins(
        _ trait: String, in module: RustModules.Module, lookup: RustLookup
    ) -> Set<RustModules.Module> {
        let resolved = rustOwners(trait, in: module, lookup: lookup)
        if !resolved.isEmpty {
            return Set(resolved.map(Self.nominalRustOwner))
        }
        let path = RustModules.pathSegments(trait).map(RustModules.typeStem)
        let imports = visibleRustImports(lookup).filter { $0.local != lookup.skipping }
        guard let expanded = RustModules.expandImports(
            path, imports: imports, absolute: trait.hasPrefix("::"), qualifier: false
        ), let name = expanded.path.last
        else { return [] }
        if !expanded.expanded, !expanded.absolute, path.count == 1, Self.preludeTraits.contains(name) {
            return [.init(crate: "", path: [name])]
        }
        if let root = expanded.path.first, ["std", "core", "alloc"].contains(root), expanded.path.count > 1 {
            let identity = Self.preludeTraits.contains(name) ? [name] : Array(expanded.path.dropFirst())
            return [.init(crate: "", path: identity)]
        }
        return []
    }

    private static let preludeTraits: Set<String> = [
        "AsMut", "AsRef", "Clone", "Copy", "Default", "DoubleEndedIterator", "Drop", "Eq", "ExactSizeIterator",
        "Extend", "Fn", "FnMut", "FnOnce", "From", "FromIterator", "Into", "IntoIterator", "Iterator", "Ord",
        "PartialEq", "PartialOrd", "ToOwned", "ToString", "TryFrom", "TryInto"
    ]

    private func rustOwners(
        _ spelling: String, in module: RustModules.Module, lookup: RustLookup?, depth: Int = 0
    ) -> Set<RustModules.Module> {
        guard depth < 64 else { return [] }
        if let projection = Self.rustProjection(spelling) {
            return projectedRustType(projection, in: module, lookup: lookup, depth: depth + 1)
        }
        return rustPath(
            RustModules.pathSegments(spelling),
            absolute: spelling.hasPrefix("::"),
            in: module,
            lookup: lookup,
            visiting: []
        )
    }

    private func rustPath(
        _ path: [String],
        absolute: Bool,
        in module: RustModules.Module,
        lookup: RustLookup?,
        visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        guard let index = rustIndex, visiting.count < 64 else { return [] }
        guard let first = path.first else { return absolute ? [] : [module] }
        let head = RustModules.typeStem(first)
        let tail = Array(path.dropFirst())
        let roots: Set<RustModules.Module>
        if !absolute, ["crate", "self", "super"].contains(first) {
            if first == "super" {
                let levels = path.prefix { $0 == "super" }.count
                guard levels <= module.path.count else { return [] }
                let parent = RustModules.Module(crate: module.crate, path: Array(module.path.dropLast(levels)))
                return Array(path.dropFirst(levels)).reduce([parent]) { parents, name in
                    Set(parents.flatMap { rustChild(name, of: $0, visiting: visiting) })
                }
            }
            roots = [first == "self" ? module : .init(crate: module.crate, path: [])]
        } else if absolute {
            roots = Set(index.externalCrates[head, default: []].subtracting([module.crate]).map {
                .init(crate: $0, path: [])
            })
        } else {
            roots = rustHead(first, in: module, lookup: lookup, visiting: visiting)
        }
        return tail.reduce(roots) { parents, name in
            Set(parents.flatMap { rustChild(name, of: $0, visiting: visiting) })
        }
    }

    private func rustHead(
        _ spelling: String,
        in module: RustModules.Module,
        lookup: RustLookup?,
        visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        let name = RustModules.typeStem(spelling)
        if let lookup {
            let visible = visibleRustImports(lookup).filter { $0.local == name && $0.local != lookup.skipping }
            if let closest = visible.map({ $0.scope?.count ?? Int.max }).min() {
                let bindings = visible.filter { ($0.scope?.count ?? Int.max) == closest }
                let targets = Set(bindings.flatMap { binding in
                    rustImportTargets(binding, file: lookup.file, in: module, visiting: visiting)
                })
                if !targets.isEmpty {
                    return specialize(targets, written: spelling)
                }
                if !bindings.allSatisfy({
                    rustImportIsValue($0, file: lookup.file, in: module, visiting: visiting)
                        || ($0.path.first == name && $0.path.last == name && $0.path.count > 1)
                }) {
                    return []
                }
            }
        }
        let local = rustChild(spelling, of: module, visiting: visiting, includingInferred: false)
        if !local.isEmpty {
            return local
        }
        if let lookup {
            let globs = visibleRustGlobs(lookup).map { RustModules.LocatedUse(file: lookup.file, entry: $0) }
            let imported = rustGlobChildren(spelling, globs: globs, in: module, visiting: visiting)
            if !imported.isEmpty {
                return imported
            }
        }
        let external = (rustIndex?.externalCrates[name] ?? []).subtracting([module.crate])
        if !external.isEmpty {
            return Set(external.map { .init(crate: $0, path: []) })
        }
        return rustChild(spelling, of: module, visiting: visiting)
    }

    private func visibleRustImports(_ lookup: RustLookup) -> [RustModules.Import] {
        let imports = rustImports[lookup.file] ?? rustIndex?.declarations[lookup.file]?.imports ?? []
        return imports.filter { $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true) }
    }

    private func visibleRustGlobs(_ lookup: RustLookup) -> [RustModules.Glob] {
        let globs = rustGlobs[lookup.file] ?? rustIndex?.declarations[lookup.file]?.globs ?? []
        return globs.filter { $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true) }
    }

    private func rustImportLookup(_ binding: RustModules.Import, file: String) -> RustLookup {
        RustLookup(
            file: file,
            inline: binding.module,
            offset: binding.scope?.lowerBound ?? -1,
            skipping: binding.path.first == binding.local ? binding.local : nil
        )
    }

    private func rustImportTargets(
        _ binding: RustModules.Import, file: String, in module: RustModules.Module, visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        let key = RustVisit.binding(module, file, binding)
        guard !visiting.contains(key) else { return [] }
        return rustPath(
            binding.path,
            absolute: binding.absolute,
            in: module,
            lookup: rustImportLookup(binding, file: file),
            visiting: visiting.union([key])
        )
    }

    private func rustImportIsValue(
        _ binding: RustModules.Import, file: String, in module: RustModules.Module, visiting: Set<RustVisit>
    ) -> Bool {
        let key = RustVisit.binding(module, file, binding)
        guard let name = binding.path.last, let index = rustIndex, !visiting.contains(key), visiting.count < 64
        else { return false }
        let visited = visiting.union([key])
        let parents = rustPath(
            Array(binding.path.dropLast()),
            absolute: binding.absolute,
            in: module,
            lookup: rustImportLookup(binding, file: file),
            visiting: visited
        )
        return !parents.isEmpty && parents.allSatisfy { parent in
            let value = RustModules.Module(crate: parent.crate, path: parent.path + [name])
            if index.valuePaths.contains(value) {
                return true
            }
            let exports = index.exports[parent, default: []].filter { $0.entry.local == name }
            return !exports.isEmpty && exports.allSatisfy {
                rustImportIsValue($0.entry, file: $0.file, in: parent, visiting: visited)
            }
        }
    }

    private func rustChild(
        _ spelling: String,
        of module: RustModules.Module,
        visiting: Set<RustVisit>,
        includingInferred: Bool = true
    ) -> Set<RustModules.Module> {
        let name = RustModules.typeStem(spelling)
        let key = RustModules.Module(crate: module.crate, path: module.path + [name])
        let visit = RustVisit.child(key)
        guard let index = rustIndex, visiting.count < 64, !visiting.contains(visit) else { return [] }
        if rustTypes[key] != nil || index.typePaths.contains(key) || index.declaresModule(key) {
            return specialize([key], written: spelling)
        }
        let visited = visiting.union([visit])
        let exports = index.exports[module, default: []].filter { $0.entry.local == name }
        let explicit = Set(exports.flatMap {
            rustImportTargets($0.entry, file: $0.file, in: module, visiting: visited)
        })
        if !explicit.isEmpty {
            return specialize(explicit, written: spelling)
        }
        if !exports.allSatisfy({ rustImportIsValue($0.entry, file: $0.file, in: module, visiting: visited) }) {
            return []
        }
        let globbed = rustGlobChildren(
            spelling, globs: index.exportGlobs[module, default: []], in: module, visiting: visited
        )
        if !globbed.isEmpty {
            return globbed
        }
        return includingInferred && index.inferredModules.contains(key) ? [key] : []
    }

    private func rustGlobChildren(
        _ spelling: String,
        globs: some Sequence<RustModules.LocatedUse<RustModules.Glob>>,
        in module: RustModules.Module,
        visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        Set(globs.flatMap { located -> [RustModules.Module] in
            let visit = RustVisit.glob(module, located.file, located.entry)
            return rustGlobModules(located, in: module, visiting: visiting)
                .flatMap { rustChild(spelling, of: $0, visiting: visiting.union([visit])) }
        })
    }

    private func rustGlobModules(
        _ located: RustModules.LocatedUse<RustModules.Glob>, in module: RustModules.Module, visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        let glob = located.entry
        let visit = RustVisit.glob(module, located.file, glob)
        guard !visiting.contains(visit) else { return [] }
        let lookup = RustLookup(file: located.file, inline: glob.module, offset: glob.scope?.lowerBound ?? -1)
        return rustPath(
            glob.path,
            absolute: glob.absolute,
            in: module,
            lookup: lookup,
            visiting: visiting.union([visit])
        )
    }

    private func specialize(_ modules: Set<RustModules.Module>, written: String) -> Set<RustModules.Module> {
        let arguments = written.dropFirst(RustModules.typeStem(written).count)
        guard !arguments.isEmpty else { return modules }
        return Set(modules.map { module in
            guard let name = module.path.last else { return module }
            return .init(crate: module.crate, path: Array(module.path.dropLast()) + [name + arguments])
        })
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

    private func projectedRustType(
        _ projection: RustProjection, in module: RustModules.Module, lookup: RustLookup?, depth: Int
    ) -> Set<RustModules.Module> {
        guard let index = rustIndex else { return [] }
        let owners = rustOwners(projection.owner, in: module, lookup: lookup, depth: depth)
        let traits = rustOwners(projection.trait, in: module, lookup: lookup, depth: depth)
        guard owners.count == 1, traits.count == 1, let owner = owners.first, let trait = traits.first
        else { return [] }
        var matching: [Set<RustModules.Module>] = []
        for located in rustAssociatedTypes[projection.member, default: []] {
            let file = located.file
            let entry = located.declaration
            for location in index.modules(at: file) {
                let context = RustModules.Module(crate: location.crate, path: location.path + entry.module)
                let local = RustLookup(file: file, inline: entry.module, offset: entry.offset)
                let declaredOwners = rustPath(
                    RustModules.pathSegments(entry.owner),
                    absolute: entry.owner.hasPrefix("::"),
                    in: context,
                    lookup: local,
                    visiting: []
                )
                guard declaredOwners.count == 1, let declared = declaredOwners.first,
                      rustOwners(entry.trait, in: context, lookup: local, depth: depth) == [trait],
                      let bindings = rustProjectionBindings(
                          entry,
                          declared: (declared, (context, local)),
                          written: (owner, (module, lookup)),
                          depth: depth
                      )
                else { continue }
                let path = RustModules.pathSegments(entry.target)
                if path.first.map(entry.typeParameters.contains) == true {
                    guard path.count == 1, let parameter = path.first, let argument = bindings[parameter]
                    else { return [] }
                    matching.append(rustOwners(argument, in: module, lookup: lookup, depth: depth))
                } else {
                    matching.append(rustOwners(entry.target, in: context, lookup: local, depth: depth))
                }
            }
        }
        return matching.count == 1 ? matching[0] : []
    }

    private typealias RustTypeLocation = (module: RustModules.Module, lookup: RustLookup?)

    private typealias ScopedRustOwner = (owner: RustModules.Module, location: RustTypeLocation)

    private func rustProjectionBindings(
        _ entry: RustModules.AssociatedType, declared: ScopedRustOwner, written: ScopedRustOwner, depth: Int
    ) -> [String: String]? {
        guard Self.nominalRustOwner(declared.owner) == Self.nominalRustOwner(written.owner) else { return nil }
        let parameters = Self.rustArguments(of: declared.owner) ?? []
        let arguments = Self.rustArguments(of: written.owner) ?? []
        guard parameters.count == arguments.count else { return nil }

        var bindings: [String: String] = [:]
        for (parameter, actual) in zip(parameters, arguments) {
            let binder = RustModules.identifier(parameter)
            if entry.typeParameters.contains(binder) {
                if let previous = bindings[binder],
                   !sameRustArgument(previous, written.location, actual, written.location, depth: depth)
                {
                    return nil
                }
                bindings[binder] = actual
            } else if !sameRustArgument(parameter, declared.location, actual, written.location, depth: depth) {
                return nil
            }
        }
        return bindings
    }

    private func sameRustArgument(
        _ expected: String, _ declaration: RustTypeLocation, _ actual: String, _ reader: RustTypeLocation, depth: Int
    ) -> Bool {
        guard depth < 64 else { return false }
        let declared = rustOwners(expected, in: declaration.module, lookup: declaration.lookup, depth: depth)
        let written = rustOwners(actual, in: reader.module, lookup: reader.lookup, depth: depth)
        if declared.isEmpty, written.isEmpty {
            return expected == actual && !expected.contains("<")
        }
        guard declared.count == 1, written.count == 1, let left = declared.first, let right = written.first,
              Self.nominalRustOwner(left) == Self.nominalRustOwner(right)
        else { return false }
        let parameters = Self.rustArguments(of: left) ?? []
        let arguments = Self.rustArguments(of: right) ?? []
        return parameters.count == arguments.count && zip(parameters, arguments).allSatisfy { parameter, argument in
            sameRustArgument(parameter, declaration, argument, reader, depth: depth + 1)
        }
    }

    private static func rustArguments(of module: RustModules.Module) -> [String]? {
        guard let last = module.path.last, let open = last.firstIndex(of: "<"), last.last == ">" else { return nil }
        let syntax = RustTypeSpelling(String(last[last.index(after: open) ..< last.index(before: last.endIndex)]))
        let separators = syntax.topLevelOffsets().filter { syntax.matches(",", at: $0) }
        return zip([0] + separators.map { $0 + 1 }, separators + [syntax.count])
            .map { start, end in syntax.normalized(start ..< end) }.filter { !$0.isEmpty }
    }

    private static func nominalRustOwner(_ module: RustModules.Module) -> RustModules.Module {
        guard let last = module.path.last else { return module }
        return .init(crate: module.crate, path: Array(module.path.dropLast()) + [RustModules.typeStem(last)])
    }

    private func hasRustType(_ module: RustModules.Module, includingTests: Bool) -> Bool {
        rustTypes[Self.nominalRustOwner(module), default: []].contains {
            includingTests || rustIndex?.isTest($0.file) != true
        }
    }

    /// Distinguishes a missing declaration (a constructor may still be inferred) from differing or unknown results.
    func rustResult(
        of callable: String, through owner: String, in module: [String], file: String, at offset: Int
    ) -> RustResultType?? {
        guard let index = rustIndex else { return nil }
        let inline = Array(module.dropFirst(RustModules.module(ofPath: file).count))
        let lookup = RustLookup(file: file, inline: inline, offset: offset)
        let includingTests = index.isTest(file)
        let own = owner == "Self" ? rustSelfContexts[file, default: []]
            .filter { $0.body.contains(offset) }.min { $0.body.count < $1.body.count } : nil
        let named = rustResults[RustModules.identifier(callable), default: []].filter {
            includingTests || !$0.scope.isTest
        }
        var candidates: Set<RustCallableResult> = []
        var missing = false
        for location in index.modules(at: file) {
            let context = RustModules.Module(crate: location.crate, path: location.path + inline)
            let owners: Set<RustModules.Module> = if let own {
                [.init(crate: location.crate, path: own.path)]
            } else {
                rustOwners(owner, in: context, lookup: lookup)
            }
            for path in owners {
                let exact = named.filter { $0.owner == path }
                var matched = exact.isEmpty ? named.filter { $0.owner == Self.nominalRustOwner(path) } : exact
                if let own {
                    matched = matched.filter {
                        let actual = RustModules.receiverIndirections($0.ownerSpelling)
                        return actual == RustModules.receiverIndirections(own.spelling)
                            && ($0.trait == nil || $0.trait == own.trait)
                    }
                }
                if let inherent = Self.inherentRustResults(in: matched) {
                    matched = inherent
                }
                missing = missing || matched.isEmpty
                candidates.formUnion(matched)
            }
            missing = missing || owners.isEmpty
        }
        guard !candidates.isEmpty else { return nil }
        guard !missing else { return .some(nil) }
        return .some(agreedRustResult(candidates, includingTests: includingTests))
    }

    private static func inherentRustResults(in candidates: Set<RustCallableResult>) -> Set<RustCallableResult>? {
        let inherent = candidates.filter { $0.trait == nil }
        return inherent.isEmpty ? nil : inherent
    }

    private func agreedRustResult(_ candidates: Set<RustCallableResult>, includingTests: Bool) -> RustResultType? {
        let declarations = candidates.compactMap(\.result)
        guard declarations.count == candidates.count,
              Set(declarations.map(\.indirections)).count == 1,
              var selected = declarations.min(by: {
                  ($0.module.crate, $0.scope.path, $0.scope.rustOffset ?? -1)
                      < ($1.module.crate, $1.scope.path, $1.scope.rustOffset ?? -1)
              })
        else { return nil }
        var origins: Set<RustModules.Module> = []
        for result in declarations {
            let resolved = RustModules.receiverPointee(result.spelling) == "Self"
                ? [result.owner] : rustTypeOrigins(
                    result.spelling, in: result.module, from: result.scope, includingTests: includingTests
                )
            guard !resolved.isEmpty else { return nil }
            origins.formUnion(resolved)
        }
        let physical = Set(origins.flatMap { rustTypes[Self.nominalRustOwner($0), default: []] })
        guard physical.count == 1, Set(origins.map(\.path)).count == 1 else { return nil }
        selected.origins = origins
        return selected
    }
}

private extension Set<RustModules.Module> {
    func isSubsetOfTrait(_ origins: Self) -> Bool {
        count == 1 && isSubset(of: origins)
    }
}
