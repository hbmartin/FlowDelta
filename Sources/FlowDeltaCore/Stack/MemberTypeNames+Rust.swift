extension MemberTypeNames {
    struct RustLookup: Hashable {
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

    package func rustPinnedPointee(_ spelling: String, in module: RustModules.Module, scope: MemberScope) -> String? {
        guard RustModules.receiverIndirections(spelling).isEmpty else { return nil }
        let parts = RustModules.pathSegments(spelling)
        guard let name = parts.last, let argument = Self.rustArguments(in: name).first,
              Self.rustArguments(in: name).count == 1
        else { return nil }
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        guard rustOwners(spelling, in: module, lookup: lookup).isEmpty,
              let expanded = RustModules.expandImports(
                  parts.map(RustModules.typeStem),
                  imports: visibleRustImports(lookup),
                  absolute: spelling.hasPrefix("::"),
                  qualifier: false
              ),
              expanded.path == ["std", "pin", "Pin"] || expanded.path == ["core", "pin", "Pin"],
              expanded.absolute || !hasRustLocalOwner(expanded.path[0], in: module)
        else { return nil }
        return argument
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

    package enum RustTraitOrigin: Hashable, Sendable {
        case indexed(RustModules.Module)
        case standard([String])
        case dependency([String])
        case glob(name: String, module: RustModules.Module, file: String, entry: RustModules.Glob)

        var name: String? {
            switch self {
            case let .indexed(module): module.path.last
            case let .standard(path), let .dependency(path): path.last
            case let .glob(name, _, _, _): name
            }
        }
    }

    package func rustTraitOrigins(
        _ trait: String, in module: RustModules.Module, scope: MemberScope
    ) -> Set<RustTraitOrigin> {
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        return rustTraitOrigins(trait, in: module, lookup: lookup)
    }

    /// Whether the trait is in scope for method lookup. The traits of the prelude that the module has always are
    /// (`rustPreludeTraits(in:)`): a glob or a declaration of the same name hides their name, not their methods. An
    /// imported trait stays in scope where an inner block binds its name to something else. A lenient lookup also
    /// takes a dependency's trait to be in scope where a re-export that the tables do not list could bring it in.
    package func rustTraitIsVisible(
        _ origins: Set<RustTraitOrigin>, in module: RustModules.Module, scope: MemberScope, lenient: Bool = false
    ) -> Bool {
        guard !origins.isEmpty else { return false }
        if origins.contains(where: { isRustPreludeTrait($0, in: module) }) {
            return true
        }
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        let names = Set(origins.compactMap(\.name))
        if names.contains(where: { rustTraitNames($0, in: module, lookup: lookup, origins: origins) }) {
            return true
        }
        let imports = visibleRustImports(lookup) + visibleRustAnonymousImports(lookup)
        if imports.contains(where: { rustImportNamesTrait($0, in: module, file: lookup.file, origins: origins) }) {
            return true
        }
        if rustGlobExposesTrait(origins, in: module, lookup: lookup) {
            return true
        }
        return lenient && rustMayReexportTrait(origins, in: module, lookup: lookup, imports: imports)
    }

    private func rustImportNamesTrait(
        _ binding: RustModules.Import, in module: RustModules.Module, file: String, origins: Set<RustTraitOrigin>
    ) -> Bool {
        let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
        return rustTraitNames(written, in: module, lookup: rustImportLookup(binding, file: file), origins: origins)
    }

    private func rustTraitNames(
        _ trait: String, in module: RustModules.Module, lookup: RustLookup, origins: Set<RustTraitOrigin>
    ) -> Bool {
        let resolved = rustTraitOrigins(trait, in: module, lookup: lookup)
        return resolved.count == 1 && resolved.isSubset(of: origins)
    }

    private struct RustTraitGlob: Hashable {
        let source: RustModules.Module
        /// A restriction must admit the final reader and every module forwarding the imported binding.
        /// Their shared ancestor describes exactly which module scopes can admit all of them.
        let audience: RustModules.Module?

        var forwardingAudience: RustModules.Module? {
            audience?.commonAncestor(with: source)
        }
    }

    private func rustGlobExposesTrait(
        _ origins: Set<RustTraitOrigin>, in module: RustModules.Module, lookup: RustLookup
    ) -> Bool {
        guard let index = rustIndex else { return false }
        var pending: [RustTraitGlob] = []
        /// Queues the modules a glob reads, or tells whether a glob of an unanalyzed crate brings the trait in.
        func follow(
            _ glob: RustModules.LocatedUse<RustModules.Glob>,
            in source: RustModules.Module,
            for audience: RustModules.Module?
        ) -> Bool {
            let modules = rustGlobModules(glob, in: source, visiting: [])
            pending.append(contentsOf: modules.map { RustTraitGlob(source: $0, audience: audience) })
            return modules.isEmpty && rustExternalGlob(glob, in: source, exposes: origins)
        }
        let globs = visibleRustGlobs(lookup).map { RustModules.LocatedUse(file: lookup.file, entry: $0) }
        if globs.contains(where: { follow($0, in: module, for: module) }) {
            return true
        }
        var visited: Set<RustTraitGlob> = []
        let directImports = visibleRustImports(lookup)
        while let hop = pending.popLast() {
            guard visited.insert(hop).inserted else { continue }
            let source = hop.source
            if index.anonymousExports[source, default: []].contains(where: {
                ($0.entry.visibility?.allows(hop.audience, from: source) ?? true)
                    && rustImportNamesTrait($0.entry, in: source, file: $0.file, origins: origins)
            }) {
                return true
            }
            // Like a type, a trait's private import is named through a glob only inside its module.
            let readsPrivate = hop.audience?.isStrictDescendant(of: source) == true
            let imports = readsPrivate ? index.moduleImports : index.exports
            if imports[source, default: []].contains(where: { located in
                let binding = located.entry
                let local = RustModules.Module(crate: module.crate, path: module.path + [binding.local])
                return (binding.visibility?.allows(hop.audience, from: source) ?? true)
                    && !index.typePaths.contains(local)
                    && !directImports.contains {
                        $0.local == binding.local && !rustImportIsValue($0, file: lookup.file, in: module, visiting: [])
                    }
                    && rustImportNamesTrait(binding, in: source, file: located.file, origins: origins)
            }) {
                return true
            }
            let audience = hop.forwardingAudience
            for glob in index.traitExportGlobs[source, default: []]
                where glob.entry.visibility?.allows(hop.audience, from: source) ?? true
            {
                if follow(glob, in: source, for: audience) {
                    return true
                }
            }
        }
        return false
    }

    func rustTraitOrigins(
        _ trait: String, in module: RustModules.Module, lookup: RustLookup
    ) -> Set<RustTraitOrigin> {
        let resolved = rustOwners(trait, in: module, lookup: lookup)
        if !resolved.isEmpty {
            return Set(resolved.map { .indexed(Self.nominalRustOwner($0)) })
        }
        let path = RustModules.pathSegments(trait).map(RustModules.typeStem)
        let imports = visibleRustImports(lookup).filter { $0.local != lookup.skipping }
        guard let expanded = RustModules.expandImports(
            path, imports: imports, absolute: trait.hasPrefix("::"), qualifier: false
        ), let root = expanded.path.first else { return [] }
        if expanded.path.count > 1 {
            guard isUnanalyzedRustCrate(root, absolute: expanded.absolute, in: module) else { return [] }
            if Self.standardRustCrates.contains(root) {
                return [.standard(Self.standardTraitPath(Array(expanded.path.dropFirst())))]
            }
            return [Self.dependencyTraitOrigin(expanded.path)]
        }
        guard !expanded.expanded, !expanded.absolute, MemberReferences.isIdentifier(root) else { return [] }
        let globs = rustGlobTraitOrigins(root, in: module, lookup: lookup)
        if globs.isEmpty, rustPreludeTraits(in: module).contains(root) {
            return [.standard([root])]
        }
        return globs
    }

    func isUnanalyzedRustCrate(_ root: String, absolute: Bool, in module: RustModules.Module) -> Bool {
        rustIndex?.externalCrates[root] == nil && (absolute
            || !["crate", "self", "super", "Self"].contains(root) && !hasRustLocalOwner(root, in: module))
    }

    func rustExternalGlobPath(
        _ located: RustModules.LocatedUse<RustModules.Glob>, in module: RustModules.Module
    ) -> [String]? {
        let glob = located.entry
        let lookup = RustLookup(file: located.file, inline: glob.module, offset: glob.scope?.lowerBound ?? -1)
        guard let expanded = RustModules.expandImports(
            glob.path, imports: visibleRustImports(lookup), absolute: glob.absolute, qualifier: false
        ), let root = expanded.path.first, isUnanalyzedRustCrate(root, absolute: expanded.absolute, in: module)
        else { return nil }
        return expanded.path
    }

    /// An opaque binding identifies a trait only within the lexical scope of the same glob.
    private func rustGlobTraitOrigins(
        _ name: String, in module: RustModules.Module, lookup: RustLookup
    ) -> Set<RustTraitOrigin> {
        var known: Set<RustTraitOrigin> = []
        var opaque: Set<RustTraitOrigin> = []
        for glob in visibleRustGlobs(lookup) {
            let located = RustModules.LocatedUse(file: lookup.file, entry: glob)
            guard let path = rustExternalGlobPath(located, in: module), let root = path.first else { continue }
            if Self.standardRustCrates.contains(root) {
                let standard = Self.standardGlobTraits[Array(path.dropFirst()), default: []]
                if let identity = standard.first(where: { $0.last == name }) {
                    known.insert(.standard(identity))
                    continue
                }
                // The prelude remains available alongside standard module globs. A module without the trait in its
                // prelude takes it from a glob that exports it, as `core::prelude::v1::*` or `core::clone::*` does.
                if Self.preludeTraits.contains(name) {
                    known.formUnion(rustStandardGlobPreludeTrait(name, glob: path, in: module))
                    continue
                }
            } else if let identity = Self.documentedDependencyTrait(path + [name]) {
                known.insert(identity)
                continue
            } else if Self.exhaustiveDependencyPreludes.contains(path) {
                // Such a prelude's named exports are all documented. Its anonymous traits are handled by dot lookup.
                continue
            }
            opaque.insert(.glob(name: name, module: module, file: lookup.file, entry: glob))
        }
        return known.union(opaque)
    }

    private func rustExternalGlob(
        _ located: RustModules.LocatedUse<RustModules.Glob>,
        in module: RustModules.Module,
        exposes origins: Set<RustTraitOrigin>
    ) -> Bool {
        guard let path = rustExternalGlobPath(located, in: module), let root = path.first else { return false }
        let isStandard = Self.standardRustCrates.contains(root)
        let standard = Array(path.dropFirst())
        return origins.contains {
            switch $0 {
            case let .standard(identity) where isStandard:
                identity.dropLast().elementsEqual(standard)
                    || Self.standardGlobTraits[standard, default: []].contains(identity)
            case let .standard(identity):
                Self.dependencyStandardAliases.contains { alias, canonical in
                    canonical == identity && alias.dropLast().elementsEqual(path)
                }
            case let .dependency(identity) where !isStandard:
                identity.dropLast().elementsEqual(path)
                    || Self.dependencyPreludeTraits[path, default: []].contains(identity)
                    || Self.dependencyAliases.contains { alias, canonical in
                        canonical == identity && alias.dropLast().elementsEqual(path)
                    }
            default:
                false
            }
        }
    }

    func rustOwners(
        _ spelling: String, in module: RustModules.Module, lookup: RustLookup?, depth: Int = 0
    ) -> Set<RustModules.Module> {
        guard depth < 64 else { return [] }
        if spelling.hasPrefix("<"), let projected = rustProjectedOwners(
            spelling,
            in: module,
            lookup: lookup,
            depth: depth
        ) {
            return projected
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
                    Set(parents.flatMap { rustChild(name, of: $0, reader: module, visiting: visiting) })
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
            Set(parents.flatMap { rustChild(name, of: $0, reader: module, visiting: visiting) })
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
        let local = rustChild(spelling, of: module, reader: nil, visiting: visiting, includingInferred: false)
        if !local.isEmpty {
            return local
        }
        if let lookup {
            let globs = visibleRustGlobs(lookup).map { RustModules.LocatedUse(file: lookup.file, entry: $0) }
            let imported = rustGlobChildren(spelling, globs: globs, in: module, reader: module, visiting: visiting)
            if !imported.isEmpty {
                return imported
            }
        }
        let external = (rustIndex?.externalCrates[name] ?? []).subtracting([module.crate])
        if !external.isEmpty {
            return Set(external.map { .init(crate: $0, path: []) })
        }
        return rustChild(spelling, of: module, reader: nil, visiting: visiting)
    }

    func visibleRustImports(_ lookup: RustLookup) -> [RustModules.Import] {
        let imports = rustImports[lookup.file] ?? rustIndex?.declarations[lookup.file]?.imports ?? []
        return imports.filter { $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true) }
    }

    func visibleRustAnonymousImports(_ lookup: RustLookup) -> [RustModules.Import] {
        let imports = rustAnonymousImports[lookup.file] ?? rustIndex?.declarations[lookup.file]?.anonymousImports ?? []
        return imports.filter { $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true) }
    }

    func visibleRustTypeImports(_ lookup: RustLookup, in module: RustModules.Module) -> [RustModules.Import] {
        visibleRustImports(lookup).filter {
            $0.local != lookup.skipping && !rustImportIsValue($0, file: lookup.file, in: module, visiting: [])
        }
    }

    func visibleRustGlobs(_ lookup: RustLookup) -> [RustModules.Glob] {
        let globs = rustGlobs[lookup.file] ?? rustIndex?.declarations[lookup.file]?.globs ?? []
        return globs.filter { $0.module == lookup.inline && ($0.scope?.contains(lookup.offset) ?? true) }
    }

    func rustImportLookup(_ binding: RustModules.Import, file: String) -> RustLookup {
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

    /// A name `module` declares or imports, as `reader` sees it: a reader strictly inside the module also sees its
    /// private imports and globs.
    private func rustChild(
        _ spelling: String,
        of module: RustModules.Module,
        reader: RustModules.Module?,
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
        let readsPrivate = reader?.isStrictDescendant(of: module) == true
        let imports = readsPrivate ? index.moduleImports : index.exports
        let exports = imports[module, default: []].filter { $0.entry.local == name }
        let explicit = Set(exports.flatMap {
            rustImportTargets($0.entry, file: $0.file, in: module, visiting: visited)
        })
        if !explicit.isEmpty {
            return specialize(explicit, written: spelling)
        }
        if !exports.allSatisfy({ rustImportIsValue($0.entry, file: $0.file, in: module, visiting: visited) }) {
            return []
        }
        let globs = readsPrivate ? index.moduleGlobs : index.exportGlobs
        let globbed = rustGlobChildren(
            spelling, globs: globs[module, default: []], in: module, reader: reader, visiting: visited
        )
        if !globbed.isEmpty {
            return globbed
        }
        return includingInferred && index.inferredModules.contains(key) ? [key] : []
    }

    /// The names globs declared in `module` read for `reader`. A private name of a glob's module passes on only if
    /// the reader and every module forwarding it lie inside that module, so the next hop reads for their common
    /// ancestor.
    private func rustGlobChildren(
        _ spelling: String,
        globs: some Sequence<RustModules.LocatedUse<RustModules.Glob>>,
        in module: RustModules.Module,
        reader: RustModules.Module?,
        visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        let audience = reader?.commonAncestor(with: module)
        return Set(globs.flatMap { located -> [RustModules.Module] in
            let visit = RustVisit.glob(module, located.file, located.entry)
            return rustGlobModules(located, in: module, visiting: visiting)
                .flatMap { rustChild(spelling, of: $0, reader: audience, visiting: visiting.union([visit])) }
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

    func hasRustLocalOwner(_ name: String, in module: RustModules.Module) -> Bool {
        !rustChild(name, of: module, reader: nil, visiting: [], includingInferred: false).isEmpty
    }

    package static func nominalRustOwner(_ module: RustModules.Module) -> RustModules.Module {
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
        let named = rustResults[RustModules.identifier(callable), default: []].filter {
            includingTests || !$0.scope.isTest
        }
        var candidates: Set<RustCallableResult> = []
        var missing = false
        var known = false
        for location in index.modules(at: file) {
            let context = RustModules.Module(crate: location.crate, path: location.path + inline)
            if owner == "Self", let own = rustSelfContext(at: offset, in: file) {
                let selected = rustSelfResults(named, own: own, module: context, scope: own.scope.atRustOffset(offset))
                known = known || selected != nil
                missing = missing || selected?.isEmpty != false
                candidates.formUnion(selected ?? [])
                continue
            }
            let owners = rustOwners(owner, in: context, lookup: lookup)
            for path in owners {
                let exact = named.filter { $0.owner == path }
                var matched = exact.isEmpty ? named.filter { $0.owner == Self.nominalRustOwner(path) } : exact
                if let inherent = Self.inherentRustResults(in: matched) {
                    matched = inherent
                }
                missing = missing || matched.isEmpty
                candidates.formUnion(matched)
            }
            missing = missing || owners.isEmpty
        }
        if known, missing {
            return .some(nil)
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
        // Declarations at one path in one file differ only by `#[cfg]`, so they are one type.
        let files = Set(origins.flatMap { rustTypes[Self.nominalRustOwner($0), default: []].map(\.file) })
        guard files.count == 1, Set(origins.map(\.path)).count == 1 else { return nil }
        selected.origins = origins
        return selected
    }
}
