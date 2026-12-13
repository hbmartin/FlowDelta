import FlowDeltaCore

extension CallResolver {
    func resolveRustBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        agreedRustTarget(for: caller) { module in
            let imports = rustUses(of: caller, at: site.offset)
            if let imported = visibleRustImport(site.name, in: imports) {
                guard let name = imported.path.last else { return nil }
                let modules = caller.callables.rustModules.qualifierModules(
                    Array(imported.path.dropLast()), from: module, imports: imports, absolute: imported.absolute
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
                let modules = caller.callables.rustModules.qualifierModules(
                    glob.path, from: module, imports: imports, absolute: glob.absolute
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
            return pick(
                rustImpls(matching.isEmpty ? candidates : matching, preferring: rustOwnIndirections(of: caller)),
                for: site,
                as: .receiver
            )
        }
        if let typed = RustModules.qualifiedTrait(in: operand) {
            return resolveRustType(typed.owner, trait: typed.trait, site: site, for: caller)
        }
        let segments = RustModules.pathSegments(operand)
        let absolute = operand.hasPrefix("::")
        if let found = agreedRustTarget(for: caller, resolve: { module in
            let modules = caller.callables.rustModules.qualifierModules(
                segments, from: module, imports: rustUses(of: caller, at: site.offset), absolute: absolute
            )
            return pick(rustFunctions(named: site.name, in: modules, for: caller), for: site, as: .direct)
        }) {
            return found
        }
        return resolveRustType(operand, trait: nil, site: site, for: caller)
    }

    private func resolveRustType(_ spelling: String, trait: String?, site: CallSite, for caller: Caller) -> Resolved? {
        let pointee = RustModules.receiverPointee(spelling)
        let indirections = RustModules.receiverIndirections(spelling)
        let parts = RustModules.pathSegments(pointee)
        guard let writtenType = parts.last else { return nil }
        let imports = rustUses(of: caller, at: site.offset)
        let absolute = pointee.hasPrefix("::")
        let explicit = !absolute && parts.count == 1 ? visibleRustImport(writtenType, in: imports) : nil
        let effective = explicit?.path ?? parts
        guard let type = effective.last else { return nil }
        let base = RustModules.typeStem(type)
        let owners = agreedRustTarget(for: caller) { module in
            let origins = caller.callables.rustModules.qualifierModules(
                Array(effective.dropLast()), from: module, imports: imports, absolute: explicit?.absolute ?? absolute
            )
            let candidates = caller.candidates(named: site.name).filter { callable in
                !callable.isFree && (trait == nil || RustModules.pathSegments(callable.rustTrait ?? "").last
                    == RustModules.pathSegments(trait ?? "").last)
            }
            func matches(_ callable: Callable, owner: String) -> Bool {
                origins.contains { origin in
                    callable.rustModules.contains { $0.crate == origin.crate }
                        && callable.containerPath == origin.path + [owner]
                }
            }
            let applicable = trait == nil ? candidates : candidates.filter {
                RustModules.receiverIndirections($0.rustImplOwner ?? "") == indirections
            }
            let specific = applicable.filter { matches($0, owner: type) }
            let matching = specific.isEmpty ? applicable.filter { matches($0, owner: base) } : specific
            guard trait == nil else { return pick(matching, for: site, as: .receiver) }
            let inherent = matching.filter { $0.rustTrait == nil }
            return pick(rustImpls(inherent.isEmpty ? matching : inherent), for: site, as: .receiver)
        }
        if owners != nil || explicit != nil || effective.count > 1 || trait != nil || absolute {
            return owners
        }
        return resolveType(type, site: site, for: caller)
    }

    /// A type and a reference to it share the type as their container, so their impls' methods of one name are told
    /// apart by the indirection of the impl's owner. A method call tries the type itself first: `set.into_iter()` and
    /// `Set::into_iter(set)` take `impl IntoIterator for Set`, not the one `for &Set`. `self` and `Self` in an impl
    /// for a reference are that reference, so the caller passes its own indirections to prefer. Impls for references
    /// alone stay, so that the only one is taken.
    func rustImpls(_ candidates: [Callable], preferring indirections: [String] = []) -> [Callable] {
        for preferred in [indirections, []] {
            let impls = candidates.filter { RustModules.receiverIndirections($0.rustImplOwner ?? "") == preferred }
            if !impls.isEmpty {
                return impls
            }
        }
        return candidates
    }

    /// The indirections of the owner of the impl that the caller is declared in: `["&"]` in `impl Tr for &Set`.
    func rustOwnIndirections(of caller: Caller) -> [String] {
        RustModules.receiverIndirections(caller.entity.resolvedContainerPath.last ?? "")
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
}
