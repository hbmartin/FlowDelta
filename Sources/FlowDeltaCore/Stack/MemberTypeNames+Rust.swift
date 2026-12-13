extension MemberTypeNames {
    private struct RustLookup {
        let file: String
        let inline: [String]
        let offset: Int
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

    private func rustOwners(_ spelling: String, in module: RustModules.Module, lookup: RustLookup?)
        -> Set<RustModules.Module>
    {
        if let projection = Self.rustProjection(spelling) {
            return projectedRustType(projection, in: module, lookup: lookup)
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
        visiting: Set<RustModules.Module>
    ) -> Set<RustModules.Module> {
        guard let index = rustIndex else { return [] }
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
        visiting: Set<RustModules.Module>
    ) -> Set<RustModules.Module> {
        let name = RustModules.typeStem(spelling)
        if let lookup {
            let visible = rustImports[lookup.file, default: []].filter {
                $0.local == name && $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true)
            }
            if let closest = visible.map({ $0.scope?.count ?? Int.max }).min() {
                let bindings = visible.filter { ($0.scope?.count ?? Int.max) == closest }
                let targets = Set(bindings.flatMap { binding in
                    rustPath(
                        binding.path, absolute: binding.absolute, in: module, lookup: nil, visiting: visiting
                    )
                })
                if !targets.isEmpty {
                    return specialize(targets, written: spelling)
                }
                // A value imported as the name of its crate leaves that crate available in the type namespace.
                if !bindings.allSatisfy({ $0.path.first == name && $0.path.last == name && $0.path.count > 1 }) {
                    return []
                }
            }
        }
        let local = rustChild(spelling, of: module, visiting: visiting, includingInferred: false)
        if !local.isEmpty {
            return local
        }
        if let lookup {
            let globs = rustGlobs[lookup.file, default: []].filter {
                $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true)
            }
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

    private func rustChild(
        _ spelling: String,
        of module: RustModules.Module,
        visiting: Set<RustModules.Module>,
        includingInferred: Bool = true
    ) -> Set<RustModules.Module> {
        let name = RustModules.typeStem(spelling)
        let key = RustModules.Module(crate: module.crate, path: module.path + [name])
        guard let index = rustIndex, visiting.count < 64, !visiting.contains(key) else { return [] }
        if rustTypes[key] != nil || index.declaresModule(key) {
            return specialize([key], written: spelling)
        }
        let visited = visiting.union([key])
        let exports = index.exports[module, default: []].filter { $0.local == name }
        if !exports.isEmpty {
            return specialize(Set(exports.flatMap {
                rustPath($0.path, absolute: $0.absolute, in: module, lookup: nil, visiting: visited)
            }), written: spelling)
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
        globs: some Sequence<RustModules.Glob>,
        in module: RustModules.Module,
        visiting: Set<RustModules.Module>
    ) -> Set<RustModules.Module> {
        Set(globs.flatMap { glob in
            rustPath(glob.path, absolute: glob.absolute, in: module, lookup: nil, visiting: visiting).flatMap {
                rustChild(spelling, of: $0, visiting: visiting)
            }
        })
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

    private func projectedRustType(_ projection: RustProjection, in module: RustModules.Module, lookup: RustLookup?)
        -> Set<RustModules.Module>
    {
        guard let index = rustIndex else { return [] }
        let owners = rustOwners(projection.owner, in: module, lookup: lookup)
        let traits = rustOwners(projection.trait, in: module, lookup: lookup)
        guard owners.count == 1, traits.count == 1, let owner = owners.first, let trait = traits.first
        else { return [] }
        var matching: [Set<RustModules.Module>] = []
        for (file, entries) in rustAssociatedTypes {
            for location in index.modules(at: file) where location.crate == owner.crate {
                for entry in entries where entry.name == projection.member {
                    let context = RustModules.Module(crate: location.crate, path: location.path + entry.module)
                    let local = RustLookup(file: file, inline: entry.module, offset: -1)
                    let declaredOwners = rustPath(
                        RustModules.pathSegments(entry.owner),
                        absolute: entry.owner.hasPrefix("::"),
                        in: context,
                        lookup: local,
                        visiting: []
                    )
                    guard declaredOwners.count == 1, let declared = declaredOwners.first,
                          declared == owner || Self.isRustBlanket(entry, declared: declared, owner: owner),
                          rustOwners(entry.trait, in: context, lookup: local) == [trait]
                    else { continue }
                    let path = RustModules.pathSegments(entry.target)
                    guard path.first.map(entry.typeParameters.contains) != true else { return [] }
                    matching.append(rustPath(
                        path,
                        absolute: entry.target.hasPrefix("::"),
                        in: context,
                        lookup: local,
                        visiting: []
                    ))
                }
            }
        }
        return matching.count == 1 ? matching[0] : []
    }

    private static func isRustBlanket(
        _ entry: RustModules.AssociatedType, declared: RustModules.Module, owner: RustModules.Module
    ) -> Bool {
        guard nominalRustOwner(declared) == nominalRustOwner(owner), let last = declared.path.last,
              let open = last.firstIndex(of: "<"), last.last == ">"
        else { return false }
        let arguments = last[last.index(after: open) ..< last.index(before: last.endIndex)].split(separator: ",")
        return !arguments.isEmpty && arguments.allSatisfy { entry.typeParameters.contains(String($0)) }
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
                        return actual == RustModules.receiverIndirections(own.spelling) && $0.trait == own.trait
                    }
                } else if let inherent = Self.inherentRustResults(in: matched) {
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
