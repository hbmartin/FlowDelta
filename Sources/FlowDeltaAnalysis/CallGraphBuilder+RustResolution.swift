import FlowDeltaCore

/// What a Rust dot call's receiver says about the impls the call can reach.
struct RustDotReceiver {
    /// The crate of the receiver's type, when the type is known.
    var crate: String?
    /// The module, of those that compile the caller, whose crate's impls and traits in scope check the call.
    var module: RustModules.Module?
    /// The receiver's form, when it is known (`rustImpls(_:receiver:isPinned:)`).
    var indirections: [String]?
    var isPinned = false
    /// The modules that declare a candidate's impl and whose written self type names the receiver's type, by the
    /// candidate's node, for an impl that reaches the type only through some of the modules that include its file
    /// (`rustInclusions(of:at:receiver:for:)`). The trait in scope is checked as these modules name it.
    var inclusions: [StableID: Set<RustModules.Module>] = [:]
    /// Where the receiver's type is written, which is where its generic arguments are read, when that is known.
    var site: RustArgumentSite?
}

/// The modules of one crate that declare a trait impl and whose written self type names a receiver's type
/// (`CallResolver.rustInclusions(of:in:naming:of:for:)`).
struct RustNamingInclusions {
    /// Those whose generic arguments may be the receiver's.
    var naming: Set<RustModules.Module> = []
    /// Those whose generic arguments are known to differ from the receiver's.
    var differing: Set<RustModules.Module> = []

    /// Whether some name the type and each of them with other arguments, so that the crate's impl is none of the
    /// type's, rather than one whose written type says nothing.
    var provesMismatch: Bool {
        naming.isEmpty && !differing.isEmpty
    }
}

extension CallResolver {
    /// Each module that compiles the caller names the receiver's type by its own origins, and checks the impls of the
    /// type's crate and of its own crate with the traits in scope there. A file that a library and a binary both
    /// compile can so reach a different impl in each crate, and the call has a target only when every module that
    /// names the type agrees on one. A module that names no origin says nothing. The type is written at `written`,
    /// in its module or else in each module that names it, and where that is unknown its arguments say nothing.
    func resolveRustReceiver(
        _ origins: [RustModules.Module: Set<RustModules.Module>],
        indirections: [String]?,
        pinned: Bool = false,
        written: RustArgumentSite? = nil,
        site: CallSite,
        for caller: Caller
    ) -> Resolved? {
        var answer: Resolved?
        for (module, owned) in origins {
            for origin in owned {
                var receiver = RustDotReceiver(
                    crate: origin.crate, module: module, indirections: indirections, isPinned: pinned
                )
                receiver.site = written.map { written in
                    var site = written
                    site.module = written.module ?? module
                    return site
                }
                guard let found = resolveTypePath(origin.path, written: nil, site: site, for: caller, rust: receiver),
                      answer == nil || answer?.node == found.node
                else { return nil }
                answer = found
            }
        }
        return answer
    }

    /// Whether a callable of the receiver type's path is one of its impls: one of the type's crate, or a trait impl of
    /// the checking module's crate whose written self type names the type where the impl is declared, as a binary
    /// implements its own trait for a type of its library that it re-exports. The written type is resolved in each
    /// module of that crate that declares the impl, with the imports in scope there, so an absolute path or one into
    /// an unanalyzed crate, which only shares the spelling of the type's path, names no type of the library. Each
    /// module that includes the impl's file is an impl of its own, so the impl reaches the type when one of them
    /// names it alone, whatever type another inclusion of the file names, and those inclusions alone then say which
    /// trait the impl is of (`rustReceiver(_:reaching:at:for:)`). An impl of the type's own crate reaches the type
    /// even where none of that crate's inclusions resolves to it alone, as the impl's path already names it and a
    /// written type that does not resolve says nothing, but not where each of them that names the type has generic
    /// arguments known to differ from the receiver's, and no other crate's inclusion names it. Nil without a known
    /// receiver type.
    func rustReaches(
        _ callable: Callable, at path: [String], receiver: RustDotReceiver, for caller: Caller
    ) -> Bool? {
        guard let crate = receiver.crate else { return nil }
        if index.isRustCrate(crate, at: callable.path, side: caller.scope.side) {
            return rustInclusions(of: callable, at: path, receiver: receiver, for: caller)?.isEmpty != true
        }
        return rustInclusions(of: callable, at: path, receiver: receiver, for: caller)?.isEmpty == false
    }

    /// Whether a trait impl in a file that modules at different paths include, as `#[path]` includes one file as two
    /// modules, has an inclusion in the receiver type's crate or the checking module's crate whose written self type
    /// names the type at `path` alone. The impl's one type path is then read from the file's conventional module
    /// and need not be the type's path, so an inclusion that names the type makes the impl a candidate for it.
    func rustIncludes(_ callable: Callable, at path: [String], receiver: RustDotReceiver, for caller: Caller) -> Bool {
        guard let crate = receiver.crate, callable.rustTraitScope != nil, let first = callable.rustModules.first,
              callable.rustModules.contains(where: { $0.path != first.path })
        else { return false }
        return Set([crate, receiver.module?.crate].compactMap(\.self)).contains { declaring in
            let found = rustInclusions(of: callable, in: declaring, naming: path, of: receiver, for: caller)
            return found?.naming.isEmpty == false
        }
    }

    /// The modules that declare the impl and whose written self type names the receiver's type at `path`, alone, with
    /// the imports in scope where each declares it (`rustReaches`). Where the type's crate does not compile the impl,
    /// these are the checking module's crate's. Where it does, they are its inclusions that name the type, where it
    /// includes the impl's file more than once and one of them does, or else all of its own, as the impl's path then
    /// names the type; and with them the inclusions of every other crate that name the type, as a crate that
    /// includes the file for a type of its own implements nothing for this one. None of the type crate's own count
    /// where those that name the type all have generic arguments known to differ from the receiver's, however many
    /// times the crate includes the file (`RustNamingInclusions.provesMismatch`). Nil for an impl of no trait, where
    /// the type's crate alone compiles the impl and all of its inclusions count, or where the type is unknown, as
    /// every declaration then counts.
    func rustInclusions(
        of callable: Callable, at path: [String], receiver: RustDotReceiver, for caller: Caller
    ) -> Set<RustModules.Module>? {
        let side = caller.scope.side
        guard let crate = receiver.crate else { return nil }
        guard !index.isRustCrate(crate, at: callable.path, side: side) else {
            guard callable.rustTraitScope != nil else { return nil }
            let own = callable.rustModules.filter { $0.crate == crate }
            let checked = rustInclusions(of: callable, in: crate, naming: path, of: receiver, for: caller)
            let others = Set(callable.rustModules.map(\.crate)).subtracting([crate])
            let reached: Set<RustModules.Module>
            if checked?.provesMismatch == true {
                reached = []
            } else if own.count > 1, let naming = checked?.naming, !naming.isEmpty {
                reached = naming
            } else if others.isEmpty {
                return nil
            } else {
                reached = own
            }
            return others.reduce(reached) { found, other in
                let checked = rustInclusions(of: callable, in: other, naming: path, of: receiver, for: caller)
                return found.union(checked?.naming ?? [])
            }
        }
        guard let module = receiver.module, index.isRustCrate(module.crate, at: callable.path, side: side)
        else { return [] }
        return rustInclusions(of: callable, in: module.crate, naming: path, of: receiver, for: caller)?.naming ?? []
    }

    /// The modules of `declaring` that declare the impl and whose written self type names the receiver's type at
    /// `path` alone, with the imports in scope where each declares it and each alias on the way expanded where it is
    /// declared (`MemberTypeNames.rustAliasedOwner(_:at:)`), as a binary implements its own trait for its alias of
    /// its library's type. A written type that names no known type, as an alias of a projection does
    /// (`RustAliasedOwner.unknown`), may name the type, and so counts, but never where the caller excludes such impls
    /// (`Caller.excludesUnknownOwners`), as the call then has a target only where it goes without them too
    /// (`resolveRust(_:for:)`). An inclusion that names the type counts only with no generic argument known to differ
    /// from the receiver's (`MemberTypeNames.rustArgumentsDiffer`), each read where it is written: the impl's where
    /// the impl is declared and an alias target's where the alias is, so that an impl for `Token<u8>`, or for an
    /// alias of it, is none of `Token<u16>`'s; the others that name the type are `differing`. Nil for an impl of no
    /// trait or no self type, or for a receiver of unknown type.
    private func rustInclusions(
        of callable: Callable,
        in declaring: String,
        naming path: [String],
        of receiver: RustDotReceiver,
        for caller: Caller
    ) -> RustNamingInclusions? {
        guard let crate = receiver.crate, let owner = callable.rustImplOwner, let declared = callable.rustTraitScope
        else { return nil }
        let names = index.typeNames(on: caller.scope.side)
        let type = MemberTypeNames.nominalRustOwner(RustModules.Module(crate: crate, path: path))
        var found = RustNamingInclusions()
        for declaration in callable.rustModules where declaration.crate == declaring {
            let written = RustArgumentSite(
                module: declaration, scope: declared, parameters: callable.rustImplParameters ?? []
            )
            switch names.rustAliasedOwner(owner, at: written) {
            case .unknown?:
                tally?.metUnknownOwner = true
                if !caller.excludesUnknownOwners {
                    found.naming.insert(declaration)
                }
            case let .type(named, arguments)? where named == type:
                if callable.rustImplParameters != nil, let site = receiver.site, let last = path.last,
                   names.rustArgumentsDiffer(arguments, from: last, at: site)
                {
                    found.differing.insert(declaration)
                } else {
                    found.naming.insert(declaration)
                }
            case .type?, nil:
                continue
            }
        }
        return found
    }

    /// The receiver with the inclusions of each candidate's impl that reach its type at `path`
    /// (`RustDotReceiver.inclusions`), so that another module that includes the impl's file, and names another type
    /// or trait there, does not decide whether the trait is in scope for the call.
    func rustReceiver(
        _ receiver: RustDotReceiver, reaching candidates: [Callable], at path: [String], for caller: Caller
    ) -> RustDotReceiver {
        var reaching = receiver
        for candidate in candidates {
            if let inclusions = rustInclusions(of: candidate, at: path, receiver: receiver, for: caller),
               !inclusions.isEmpty
            {
                reaching.inclusions[candidate.node] = inclusions
            }
        }
        return reaching
    }

    /// The origins of a receiver's type that each module compiling the caller names: those of the module's own crate
    /// when there are any, and otherwise all of them, as a binary names its library's types.
    func rustReceiverOrigins(
        _ origins: Set<RustModules.Module>, for caller: Caller
    ) -> [RustModules.Module: Set<RustModules.Module>] {
        Dictionary(uniqueKeysWithValues: caller.callables.rustModules.modules(of: caller.entity).map { module in
            let own = origins.filter { $0.crate == module.crate }
            return (module, own.isEmpty ? origins : own)
        })
    }

    /// The callable of the type that `name` spells, which the receiver `operand`, when it is a binding of the
    /// caller, has where its type is written (`rustWrittenSite(of:site:for:)`).
    func resolveRustWrittenReceiver(
        _ name: String, operand: String? = nil, site: CallSite, for caller: Caller
    ) -> Resolved? {
        let scope = caller.scope.atRustOffset(site.offset)
        let names = index.typeNames(on: scope.side)
        let modules = caller.callables.rustModules.modules(of: caller.entity)
        let pinned = modules.compactMap { names.rustPinnedPointee(name, in: $0, scope: scope) }
        let wrapped = pinned.count == modules.count && Set(pinned).count == 1 ? pinned.first : nil
        let owner = wrapped ?? name
        return resolveRustReceiver(
            index.rustTypeOriginsByModule(owner, in: scope),
            indirections: RustModules.receiverIndirections(owner),
            pinned: wrapped != nil,
            written: rustWrittenSite(of: operand, site: site, for: caller),
            site: site,
            for: caller
        )
    }

    /// Where the type of the caller's binding that `operand` names is written: in the caller's signature for a
    /// parameter, or at the statement of its body that spells it, with the generic parameters of the caller and of
    /// its impl or trait in scope there. Nil for any other receiver, such as a function's result, whose type another
    /// declaration writes with its own parameters.
    private func rustWrittenSite(of operand: String?, site: CallSite, for caller: Caller) -> RustArgumentSite? {
        guard let operand, let bindings = caller.body.reads?.bindings,
              let written = bindings.rustTypeSite(of: RustModules.identifier(operand), at: site.offset),
              let parameters = index.typeNames(on: caller.scope.side).rustSignatureParameters(of: caller.entity)
        else { return nil }
        return switch written {
        case .signature:
            RustArgumentSite(module: nil, scope: caller.scope, parameters: parameters)
        case let .body(offset):
            RustArgumentSite(module: nil, scope: caller.scope.atRustOffset(offset), parameters: parameters)
        }
    }

    /// An exactly visible trait that a use or a glob names, with a usable receiver, takes precedence over speculative
    /// re-exports. A trait in scope only through the implicit prelude competes with them in receiver order instead,
    /// and keeps the call only when the probe does not reach one of them at a strictly earlier step. Rust probes each
    /// step before it looks at where a method comes from, so on an owned receiver a re-exported trait's method that
    /// takes `self` comes before `Clone::clone(&self)`; at the same step the prelude trait keeps the call, as the
    /// re-export would make it ambiguous. Inherent methods and inferred trait methods still compete in receiver order
    /// when there is no exactly visible trait.
    func rustEligible(
        _ candidates: [Callable], site: CallSite, for caller: Caller, receiver: RustDotReceiver = .init()
    ) -> [Callable] {
        func reached(_ candidates: [Callable]) -> [Callable] {
            rustImpls(candidates, receiver: receiver.indirections, isPinned: receiver.isPinned)
        }
        let exact = candidates.filter { rustDotEligible($0, site: site, for: caller, receiver: receiver) }
        guard receiver.indirections != nil || exact.isEmpty else { return exact }
        let exactTraits = exact.filter { $0.rustTrait != nil }
        guard reached(exactTraits.filter { !rustIsPreludeTrait($0, site: site, receiver: receiver, for: caller) })
            .isEmpty
        else { return exact }
        let exactNodes = Set(exact.map(\.node))
        let lenient = candidates.filter {
            !exactNodes.contains($0.node)
                && rustDotEligible($0, site: site, for: caller, receiver: receiver, lenient: true)
        }
        guard !reached(exactTraits).isEmpty else { return exact + lenient }
        return reached(exactTraits + lenient).contains { exactNodes.contains($0.node) } ? exact : exact + lenient
    }

    /// Whether the candidate implements one of the traits that the implicit prelude of each module checking the call
    /// brings into method scope, and that nothing visible at the call names explicitly, by a use or by a glob of a
    /// module that exports it. Each module reads the trait as `rustDotEligible` does, so another crate that compiles
    /// the impl's file does not change how this one ranks the candidate.
    private func rustIsPreludeTrait(
        _ candidate: Callable, site: CallSite, receiver: RustDotReceiver, for caller: Caller
    ) -> Bool {
        let scope = caller.scope.atRustOffset(site.offset)
        let names = index.typeNames(on: scope.side)
        let modules = receiver.module.map { [$0] } ?? caller.callables.rustModules.modules(of: caller.entity)
        return modules.allSatisfy { module in
            let declarations = rustTraitDeclarations(of: candidate, in: module, receiver: receiver)
            return !declarations.isEmpty && declarations.values.allSatisfy { origins in
                !origins.isEmpty && origins.allSatisfy { names.isRustPreludeTrait($0, in: module, scope: scope) }
                    && !names.rustTraitIsImported(origins, in: module, scope: scope)
            }
        }
    }

    /// The trait origins by which the module checks the candidate: those of the impl as the module's own crate
    /// declares it, or else as the receiver type's crate does, in each case only where it reaches the receiver's type
    /// when that is so for some declarations (`RustDotReceiver.inclusions`). Without a known receiver type, an impl
    /// that the module's crate does not compile is checked as each crate declares it.
    private func rustTraitDeclarations(
        of candidate: Callable, in module: RustModules.Module, receiver: RustDotReceiver
    ) -> [RustModules.Module: Set<MemberTypeNames.RustTraitOrigin>] {
        let reaching = receiver.inclusions[candidate.node]
        let reached = candidate.rustTraitOrigins.filter { reaching?.contains($0.key) != false }
        let compiled = reached.filter { $0.key.crate == module.crate }
        let matching = compiled.isEmpty ? reached.filter { $0.key.crate == receiver.crate } : compiled
        return receiver.crate == nil && matching.isEmpty ? candidate.rustTraitOrigins : matching
    }

    /// The module that checks the receiver's impls, or else each module that compiles the caller, finds the trait
    /// in scope as `rustTraitDeclarations(of:in:receiver:)` reads it.
    private func rustDotEligible(
        _ candidate: Callable, site: CallSite, for caller: Caller, receiver: RustDotReceiver, lenient: Bool = false
    ) -> Bool {
        guard candidate.parameters?.takesRustReceiver == true else { return false }
        guard let trait = candidate.rustTrait else { return true }
        let scope = caller.scope.atRustOffset(site.offset)
        let modules = receiver.module.map { [$0] } ?? caller.callables.rustModules.modules(of: caller.entity)
        let names = index.typeNames(on: scope.side)
        let callerMethods = caller.candidates(named: RustModules.identifier(caller.entity.name))
        let enclosing = callerMethods.first { $0.node == caller.node }?.rustTraitOrigins ?? [:]
        return !modules.isEmpty && modules.allSatisfy { module in
            let declarations = rustTraitDeclarations(of: candidate, in: module, receiver: receiver)
            return !declarations.isEmpty && declarations.allSatisfy { declaration, origins in
                if origins.isEmpty {
                    guard module == declaration, let declared = candidate.rustTraitScope else { return false }
                    return names.rustUnindexedTraitIsVisible(trait, in: module, declared: declared, reader: scope)
                }
                guard origins.count == 1 else { return false }
                if names.rustTraitIsVisible(origins, in: module, scope: scope, lenient: lenient) {
                    return true
                }
                guard let identity = origins.first, enclosing[module] == origins else { return false }
                if case .glob = identity {
                    return false
                }
                return true
            }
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
            guard !caller.callables.rustModules.declaresRustValue(site.name, in: module) else { return nil }
            let inline = RustModules.inlineModules(of: caller.entity)
            let globs = caller.fileImports.rustGlobs.filter {
                $0.module == inline && ($0.scope?.contains(site.offset) ?? true)
            }
            let scopes = globs.flatMap { glob in
                let modules = caller.callables.rustModules.qualifierModules(
                    glob.path, from: module, imports: imports, absolute: glob.absolute
                )
                // A glob of an enclosing module also reads that module's private imports.
                return caller.callables.rustModules.globbedRustScopes(named: site.name, in: modules, reader: module)
                    .flatMap { name, scopes in scopes.map { (name, $0) } }
            }
            let matches = scopes.map { name, module in rustFunctions(named: name, in: [module], for: caller) }
            guard matches.allSatisfy({ !$0.isEmpty }) else { return nil }
            return pick(uniqueRustCallables(matches.flatMap(\.self)), for: site, as: .direct)
        }
    }

    func resolveRustPath(_ operand: String, site: CallSite, for caller: Caller) -> Resolved? {
        if operand == "Self" {
            let scope = caller.scope.atRustOffset(site.offset)
            let names = index.typeNames(on: scope.side)
            return agreedRustTarget(for: caller) { module in
                let targets = names.rustSelfTargets(named: site.name, in: module, scope: scope)
                let candidates = caller.candidates(named: site.name).filter { candidate in
                    targets.contains {
                        ExactPath.isSame($0.path, as: candidate.path) && $0.offset == candidate.declarationOffset
                    }
                }
                return pick(candidates, for: site, as: .receiver)
            }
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

    /// A known plain receiver cannot be pinned by method lookup. An unknown form can select a receiver only
    /// when the candidates agree; taking it as a value can discard the actual reference implementation.
    /// A pinned receiver's form is its pointer's. Without a method that takes `self` pinned, lookup goes on at the
    /// pointer's target, as a `Pin` dereferences to it.
    func rustImpls(_ candidates: [Callable], receiver: [String]?, isPinned: Bool) -> [Callable] {
        guard let receiver else {
            let forms = Set(candidates.compactMap(\.rustReceiverIndirections))
            let inherent = candidates.filter { $0.rustTrait == nil }
            guard forms.count == 1, candidates.allSatisfy({ $0.rustReceiverIndirections != nil }), !inherent.isEmpty
            else { return candidates }
            return inherent
        }
        if isPinned {
            let matching = candidates.filter { $0.rustPinnedIndirections == receiver }
            let inherent = matching.filter { $0.rustTrait == nil }
            if !matching.isEmpty {
                return inherent.isEmpty ? matching : inherent
            }
        }
        let ordinary = candidates.filter { $0.rustPinnedIndirections == nil }
        let known = ordinary.compactMap { candidate -> (Callable, [String])? in
            candidate.rustReceiverIndirections.map { (candidate, $0) }
        }
        let target = isPinned ? Array(receiver.dropFirst()) : receiver
        return known.count == ordinary.count ? Self.rustProbe(known, receiver: target) : ordinary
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
    func rustOwnerForm(operand: String?, for caller: Caller) -> (indirections: [String]?, pinned: Bool) {
        guard operand == "self" else {
            return (RustModules.receiverIndirections(caller.entity.resolvedContainerPath.last ?? ""), false)
        }
        let name = RustModules.identifier(caller.entity.name)
        let method = caller.candidates(named: name).first { $0.node == caller.node }
        return (
            method?.rustPinnedIndirections ?? method?.rustReceiverIndirections,
            method?.rustPinnedIndirections != nil
        )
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
