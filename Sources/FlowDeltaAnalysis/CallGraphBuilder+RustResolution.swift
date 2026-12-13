import FlowDeltaCore

extension CallResolver {
    func resolveRustBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        agreedRustTarget(for: caller) { module in
            let imports = rustUses(of: caller, at: site.offset)
            if let imported = visibleRustImport(site.name, in: imports) {
                guard let name = imported.path.last else { return nil }
                let modules = rustModules(
                    Array(imported.path.dropLast()),
                    from: module,
                    uses: imports,
                    caller: caller,
                    absolute: imported.absolute,
                    importing: true
                )
                return pick(rustFunctions(named: name, in: modules, for: caller), for: site, as: .direct)
            }
            let local = rustFunctions(named: site.name, in: [module], for: caller)
            if !local.isEmpty {
                return pick(local, for: site, as: .direct)
            }
            let inline = RustModules.inlineModules(of: caller.entity)
            let globs = caller.fileImports.rustGlobs.filter {
                $0.module == inline && ($0.scope?.contains(site.offset) ?? true)
            }
            let candidates = globs.flatMap { glob in
                let modules = rustModules(
                    glob.path, from: module, uses: imports, caller: caller, absolute: glob.absolute, importing: true
                )
                return rustFunctions(named: site.name, in: modules, for: caller)
            }
            return pick(uniqueRustCallables(candidates), for: site, as: .direct)
        }
    }

    func resolveRustPath(_ operand: String, site: CallSite, for caller: Caller) -> Resolved? {
        if operand == "Self" {
            let candidates = caller.candidates(named: site.name)
                .filter { !$0.isFree && $0.containerPath == caller.scope.typePath }
            let ownTrait = RustModules.trait(of: caller.entity)
            let matching = candidates.filter { $0.rustTrait == ownTrait }
            return pick(matching.isEmpty ? candidates : matching, for: site, as: .receiver)
        }
        if let typed = RustModules.qualifiedTrait(in: operand) {
            return resolveRustType(typed.owner, trait: typed.trait, site: site, for: caller)
        }
        let segments = RustModules.pathSegments(operand)
        let absolute = operand.hasPrefix("::")
        if let found = agreedRustTarget(for: caller, resolve: { module in
            let modules = rustModules(
                segments,
                from: module,
                uses: rustUses(of: caller, at: site.offset),
                caller: caller,
                absolute: absolute,
                importing: false
            )
            let local = rustFunctions(named: site.name, in: modules, for: caller)
            if !local.isEmpty || absolute || segments.first.map({ ["crate", "self", "super"].contains($0) }) != false {
                return pick(local, for: site, as: .direct)
            }
            guard let prefix = segments.first,
                  visibleRustImport(prefix, in: rustUses(of: caller, at: site.offset)) == nil
            else { return nil }
            let external = Set(otherRustCrates(named: prefix, from: module, for: caller).map {
                RustModules.Module(crate: $0, path: Array(segments.dropFirst()))
            })
            return pick(rustFunctions(named: site.name, in: external, for: caller), for: site, as: .direct)
        }) {
            return found
        }
        return resolveRustType(operand, trait: nil, site: site, for: caller)
    }

    private func resolveRustType(_ spelling: String, trait: String?, site: CallSite, for caller: Caller) -> Resolved? {
        let parts = RustModules.pathSegments(spelling)
        guard let writtenType = parts.last else { return nil }
        let imports = rustUses(of: caller, at: site.offset)
        let explicit = parts.count == 1 ? visibleRustImport(writtenType, in: imports) : nil
        let effective = explicit?.path ?? parts
        guard let type = effective.last else { return nil }
        let base = RustModules.typeStem(type)
        let owners = agreedRustTarget(for: caller) { module in
            let origins = rustModules(
                Array(effective.dropLast()),
                from: module,
                uses: imports,
                caller: caller,
                absolute: explicit?.absolute ?? spelling.hasPrefix("::"),
                importing: explicit != nil
            )
            let paths = Set(origins.map { $0.path + [type] })
            let genericPaths = Set(origins.map { $0.path + [base] })
            let candidates = caller.candidates(named: site.name).filter { callable in
                !callable.isFree && callable.rustModules.contains { origins.map(\.crate).contains($0.crate) }
                    && (trait == nil || RustModules.pathSegments(callable.rustTrait ?? "").last
                        == RustModules.pathSegments(trait ?? "").last)
            }
            let specific = candidates.filter { paths.contains($0.containerPath) }
            let matching = specific.isEmpty ? candidates.filter { genericPaths.contains($0.containerPath) } : specific
            let inherent = matching.filter { $0.rustTrait == nil }
            return pick(trait == nil && !inherent.isEmpty ? inherent : matching, for: site, as: .receiver)
        }
        if owners != nil || explicit != nil || effective.count > 1 || trait != nil || spelling.hasPrefix("::") {
            return owners
        }
        return resolveType(type, site: site, for: caller)
    }

    private func agreedRustTarget(
        for caller: Caller, resolve: (RustModules.Module) -> Resolved?
    ) -> Resolved? {
        var target: Resolved?
        for module in caller.callables.rustModules.modules(of: caller.entity) {
            guard let result = resolve(module), target == nil || target?.node == result.node else { return nil }
            target = result
        }
        return target
    }

    private func rustFunctions(
        named name: String,
        in modules: Set<RustModules.Module>,
        for caller: Caller
    ) -> [Callable] {
        caller.candidates(named: name).filter { $0.isFree && !$0.rustModules.isDisjoint(with: modules) }
    }

    private func uniqueRustCallables(_ candidates: [Callable]) -> [Callable] {
        var seen: Set<StableID> = []
        return candidates.filter { seen.insert($0.node).inserted }
    }

    private func rustUses(of caller: Caller, at offset: Int) -> [RustModules.Import] {
        let inline = RustModules.inlineModules(of: caller.entity)
        return caller.fileImports.rustImports.filter { $0.module == inline && ($0.scope?.contains(offset) ?? true) }
    }

    private func visibleRustImport(_ name: String, in imports: [RustModules.Import]) -> RustModules.Import? {
        imports.filter { $0.local == name }.min { ($0.scope?.count ?? Int.max) < ($1.scope?.count ?? Int.max) }
    }

    /// The crates other than the module's own that go by the name, as a crate never refers to itself by its name.
    private func otherRustCrates(
        named name: String, from module: RustModules.Module, for caller: Caller
    ) -> Set<String> {
        caller.callables.rustModules.externalCrates[name, default: []].subtracting([module.crate])
    }

    /// The modules that leading path segments name, once the head is expanded through the caller's visible `use`
    /// bindings. A `crate`, `self` or `super` head is relative to the caller's crate and module. Any other head of
    /// an expression path starts in the caller's module. A `use` path or an expanded binding, as in Rust 2018 and
    /// later, starts both in the module the `use` is declared in, which is the caller's, and in another crate of
    /// the head's name, so a head naming both resolves to nothing. An absolute `::` path names another crate only.
    /// A binary names its package's library by the package's name, so where the layout does not give that name
    /// (`RustModules.Index.unnamedPackageLibraries(of:)`), a head that names no crate may name that library.
    private func rustModules(
        _ segments: [String],
        from module: RustModules.Module,
        uses: [RustModules.Import],
        caller: Caller,
        absolute: Bool,
        importing: Bool
    ) -> Set<RustModules.Module> {
        var path = segments
        var absolute = absolute
        var importing = importing
        var visited: Set<String> = []
        while !absolute, let first = path.first, !["crate", "self", "super"].contains(first),
              let binding = visibleRustImport(first, in: uses), binding.path.first != first
        {
            guard visited.insert(first).inserted else { return [] }
            path = binding.path + path.dropFirst()
            absolute = binding.absolute
            importing = true
        }
        guard let first = path.first else { return absolute ? [] : [module] }
        let rest = Array(path.dropFirst())
        if !absolute {
            switch first {
            case "crate":
                return [.init(crate: module.crate, path: rest)]
            case "self":
                return [.init(crate: module.crate, path: module.path + rest)]
            case "super":
                let parents = path.prefix { $0 == "super" }.count
                guard parents <= module.path.count else { return [] }
                return [.init(
                    crate: module.crate,
                    path: Array(module.path.dropLast(parents)) + path.dropFirst(parents)
                )]
            default:
                if !importing {
                    return [.init(crate: module.crate, path: module.path + path)]
                }
            }
        }
        let index = caller.callables.rustModules
        let crates = index.externalCrates[first, default: []].isEmpty
            ? index.unnamedPackageLibraries(of: module.crate)
            : otherRustCrates(named: first, from: module, for: caller)
        let external = Set(crates.map { RustModules.Module(crate: $0, path: rest) })
        return absolute ? external : external.union([.init(crate: module.crate, path: module.path + path)])
    }
}
