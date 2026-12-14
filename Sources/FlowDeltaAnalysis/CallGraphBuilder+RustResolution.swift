import FlowDeltaCore

extension CallResolver {
    func resolveRustReceiver(
        _ origins: Set<RustModules.Module>, indirections: [String]?, site: CallSite, for caller: Caller
    ) -> Resolved? {
        var answer: Resolved?
        for origin in origins {
            guard let found = resolveTypePath(
                origin.path,
                written: nil,
                site: site,
                for: caller,
                rustCrate: origin.crate,
                rustIndirections: indirections
            ), answer == nil || answer?.node == found.node else { return nil }
            answer = found
        }
        return answer
    }

    func rustDotEligible(_ candidate: Callable, site: CallSite, for caller: Caller) -> Bool {
        guard candidate.parameters?.takesRustReceiver == true else { return false }
        guard candidate.rustTrait != nil else { return true }
        let scope = caller.scope.atRustOffset(site.offset)
        let modules = caller.callables.rustModules.modules(of: caller.entity)
        let sameModule = !modules.isEmpty && modules.isSubset(of: candidate.rustModules)
        // An external trait's identity is the path its impl names, which can miss a re-export of the caller's import.
        if candidate.rustTraitOrigins.isEmpty || sameModule && candidate.rustTraitOrigins.allSatisfy(\.crate.isEmpty) {
            return sameModule
        }
        let names = index.typeNames(on: scope.side)
        let enclosingTrait = RustModules.trait(of: caller.entity)
        return !modules.isEmpty && modules.allSatisfy { module in
            if let enclosingTrait {
                let origins = names.rustTraitOrigins(enclosingTrait, in: module, scope: caller.scope)
                if origins.count == 1, origins.isSubset(of: candidate.rustTraitOrigins) {
                    return true
                }
            }
            return names.rustTraitIsVisible(candidate.rustTraitOrigins, in: module, scope: scope)
        }
    }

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
                // A glob of an enclosing module also reads that module's private imports.
                return caller.callables.rustModules.globbedRustScopes(named: site.name, in: modules, reader: module)
                    .flatMap { rustFunctions(named: $0.key, in: $0.value, for: caller) }
            }
            return pick(uniqueRustCallables(candidates), for: site, as: .direct)
        }
    }

    func resolveRustPath(_ operand: String, site: CallSite, for caller: Caller) -> Resolved? {
        if operand == "Self" {
            let owner = RustModules.receiverIndirections(caller.entity.resolvedContainerPath.last ?? "")
            let candidates = caller.candidates(named: site.name).filter {
                !$0.isFree && $0.containerPath == caller.scope.typePath
                    && RustModules.receiverIndirections($0.rustImplOwner ?? "") == owner
            }
            // The type's inherent items come before those of any trait, the impl's own trait first among those.
            let inherent = candidates.filter { $0.rustTrait == nil }
            let ownTrait = RustModules.trait(of: caller.entity)
            let matching = candidates.filter { $0.rustTrait == ownTrait }
            let ranked = !inherent.isEmpty ? inherent : matching.isEmpty ? candidates : matching
            return pick(ranked, for: site, as: .receiver)
        }
        let qualified = RustModules.qualifiedTrait(in: operand)
        let spelling = qualified?.owner ?? operand
        let indirections = RustModules.receiverIndirections(spelling)
        let scope = caller.scope.atRustOffset(site.offset)
        let names = index.typeNames(on: scope.side)
        return agreedRustTarget(for: caller) { module in
            let owners = names.rustQualifiedOwners(
                RustModules.receiverPointee(spelling), in: module, scope: scope
            )
            guard owners.count == 1, let owner = owners.first else { return nil }
            if qualified == nil,
               let function = pick(rustFunctions(named: site.name, in: owners, for: caller), for: site, as: .direct)
            {
                return function
            }
            let nominal = owner.path.last.map { Array(owner.path.dropLast()) + [RustModules.typeStem($0)] }
            let candidates = caller.candidates(named: site.name).filter { candidate in
                !candidate.isFree && candidate.rustModules.contains { $0.crate == owner.crate }
                    && RustModules.receiverIndirections(candidate.rustImplOwner ?? "") == indirections
                    && (qualified == nil || RustModules.pathSegments(candidate.rustTrait ?? "").last
                        == RustModules.pathSegments(qualified?.trait ?? "").last)
            }
            let exact = candidates.filter { $0.containerPath == owner.path }
            let matching = exact.isEmpty ? candidates.filter { $0.containerPath == nominal } : exact
            let inherent = matching.filter { $0.rustTrait == nil }
            return pick(inherent.isEmpty ? matching : inherent, for: site, as: .receiver)
        }
    }

    /// The candidates a receiver of the form reaches first. Borrowing never makes a `Pin`, so a method that takes
    /// `self` as one comes only when no other does. A method that takes `self` through another type, such as
    /// `Box<Self>`, may be what a boxed receiver reaches first, as may a pinned one for a receiver whose form is
    /// unknown, so either keeps every candidate. Otherwise an unknown form is taken as a value, when a value reaches
    /// a candidate.
    func rustImpls(_ candidates: [Callable], receiver: [String]?) -> [Callable] {
        let known = candidates.compactMap { candidate -> (Callable, [String])? in
            candidate.rustReceiverIndirections.map { (candidate, $0) }
        }
        let pinned = candidates.filter(\.takesPinnedRustReceiver)
        guard known.count + pinned.count == candidates.count else { return candidates }
        guard let receiver else {
            let value = pinned.isEmpty ? Self.rustProbe(known, receiver: []) : []
            return value.isEmpty ? candidates : value
        }
        let found = Self.rustProbe(known, receiver: receiver)
        return found.isEmpty ? pinned : found
    }

    /// Rust tests each dereferenced receiver, followed at that level by its shared and mutable borrows, and at each
    /// of these the inherent methods before the trait methods.
    private static func rustProbe(_ known: [(Callable, [String])], receiver: [String]) -> [Callable] {
        for depth in 0 ... receiver.count {
            let remaining = Array(receiver.dropFirst(depth))
            for form in [remaining, ["&"] + remaining, ["&mut"] + remaining] {
                let matching = known.filter { $0.1 == form }.map(\.0)
                if !matching.isEmpty {
                    let inherent = matching.filter { $0.rustTrait == nil }
                    return inherent.isEmpty ? matching : inherent
                }
            }
        }
        return []
    }

    /// The form of a receiver that is the impl's own: `self` takes the one the caller's receiver gives it, while a
    /// `Self` value, such as the one `Self::default()` builds, is the impl's own type, which for an impl for a
    /// reference is that reference.
    func rustOwnerForm(operand: String?, for caller: Caller) -> [String]? {
        guard operand == "self" else {
            return RustModules.receiverIndirections(caller.entity.resolvedContainerPath.last ?? "")
        }
        let name = RustModules.identifier(caller.entity.name)
        return caller.candidates(named: name).first { $0.node == caller.node }?.rustReceiverIndirections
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
