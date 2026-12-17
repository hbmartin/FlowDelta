import Synchronization

extension MemberTypeNames {
    /// Whether some bound in a list proves its subject `Sized`, where the bounds are written: true when one does, nil
    /// when none does but one may, and false otherwise.
    func rustAnyBoundProvesSized(_ bounds: [String], in module: RustModules.Module, scope: MemberScope) -> Bool? {
        var unknown = false
        for bound in bounds {
            switch rustBoundProvesSized(bound, in: module, scope: scope) {
            case true?: return true
            case nil: unknown = true
            case false?: break
            }
        }
        return unknown ? nil : false
    }

    /// Whether a bound proves its subject `Sized`, where its trait's name resolves. A trait in the analysis answers
    /// as its supertraits do (`rustTraitImpliesSized`). A block around the bound may bind the name to its own trait
    /// instead, whose supertraits are not indexed, and the answer is then nil. Any other name proves nothing unless
    /// it may mean a standard trait that implies `Sized`, as `Clone` or `std::clone::Clone` may. Such a name is true
    /// for `Sized` or a standard trait that has it as a supertrait, false for any other standard trait, and nil when
    /// it may mean either, as when several traits, none, a glob of another crate or a dependency's item, which may
    /// re-export the standard one, may give it.
    func rustBoundProvesSized(_ bound: String, in module: RustModules.Module, scope: MemberScope) -> Bool? {
        switch rustSizedBound(bound, in: module, scope: scope) {
        case let .answer(answer): answer
        case let .trait(trait): rustTraitImpliesSized(trait, side: scope.side)
        }
    }

    /// What a bound says about its subject's size before any supertraits are read: the trait in the analysis whose
    /// supertraits answer, or else the answer itself (`rustBoundProvesSized`).
    private enum RustSizedBound: Hashable {
        case answer(Bool?)
        case trait(RustModules.Module)
    }

    private func rustSizedBound(_ bound: String, in module: RustModules.Module, scope: MemberScope) -> RustSizedBound {
        let name = Self.rustBoundTrait(bound)
        let origins = rustTraitOrigins(name, in: module, scope: scope)
        if origins.count == 1, case .indexed? = origins.first {
            // The index records a block's own trait at its module's path, as if it were the module's.
            guard case let .indexed(trait)? = rustLexicalTraitOrigins(origins, of: name, in: module, scope: scope).first
            else { return .answer(nil) }
            return .trait(trait)
        }
        guard RustModules.boundMayImplySized(bound) else { return .answer(false) }
        guard origins.count == 1, let origin = origins.first else { return .answer(nil) }
        switch origin {
        case let .standard(path):
            return .answer(path.count == 1 && path.first.map(RustModules.sizedTraits.contains) == true)
        case .indexed, .dependency, .glob:
            return .answer(nil)
        }
    }

    /// Whether a trait in the analysis implies `Sized`: true when a supertrait of each of its declarations does, each
    /// resolved where the trait is declared, and false when no supertrait may. It is nil when a supertrait may or may
    /// not, when no declaration of the trait is known, a configuration may leave one out or its declarations
    /// disagree, and where only a cycle of supertraits could decide, which rustc rejects.
    ///
    /// Each trait that the hierarchy reaches is read once, from a list of the traits still to read rather than from
    /// a call for each, so no depth is too deep. A trait tries to answer after the traits it names, and again
    /// whenever one of them answers. An answer goes only from nil to true or false, so the answers settle the same
    /// whatever the order of the bounds, and in an acyclic hierarchy each is the answer of reading it in full. The
    /// answers are kept (`RustSupertraitAnswers`), so all the calls of an analysis read a hierarchy once.
    private func rustTraitImpliesSized(_ trait: RustModules.Module, side: MemberIndex.Side) -> Bool? {
        if let kept = rustSupertraitAnswers.answer(for: trait, side: side) {
            return kept
        }
        var nodes: [RustModules.Module: RustSupertraitNode] = [:]
        // The traits whose answers are true or false; an unknown answer stays out.
        var known: [RustModules.Module: Bool] = [:]
        var visited: Set<RustModules.Module> = []
        // Each trait after the traits it names, except where a cycle returns to it.
        var order: [RustModules.Module] = []
        var stack: [(trait: RustModules.Module, named: Bool)] = [(trait, false)]
        while let (next, named) = stack.popLast() {
            if named {
                order.append(next)
                continue
            }
            guard visited.insert(next).inserted else { continue }
            if let kept = rustSupertraitAnswers.answer(for: next, side: side) {
                known[next] = kept
                continue
            }
            let node = rustSupertraitNode(next, side: side)
            nodes[next] = node
            stack.append((next, true))
            stack += node.traits.reversed().map { ($0, false) }
        }
        // The traits that wait for each trait's answer.
        var waiting: [RustModules.Module: [RustModules.Module]] = [:]
        for (waiter, node) in nodes {
            for named in Set(node.traits) where nodes[named] != nil {
                waiting[named, default: []].append(waiter)
            }
        }
        var pending = Array(order.reversed())
        while let next = pending.popLast() {
            guard known[next] == nil, let answer = nodes[next]?.answer(known) else { continue }
            known[next] = answer
            pending += waiting[next] ?? []
        }
        rustSupertraitAnswers.record(nodes.keys.map { ($0, known[$0]) }, side: side)
        return known[trait]
    }

    /// The supertraits of a trait in the analysis, as they bear on `Sized`, from `side`.
    private func rustSupertraitNode(_ trait: RustModules.Module, side: MemberIndex.Side) -> RustSupertraitNode {
        let module = RustModules.Module(crate: trait.crate, path: Array(trait.path.dropLast()))
        return RustSupertraitNode(declarations: (rustTraitSupertraits[trait] ?? []).map { entry in
            let declaration = entry.declaration
            guard let supertraits = declaration.supertraits else { return nil }
            let scope = Self.rustDeclarationScope(
                file: entry.file, path: declaration.trait, offset: declaration.offset, side: side, index: rustIndex
            )
            let bounds = supertraits.map { rustSizedBound($0, in: module, scope: scope) }
            // A bound that proves `Sized` decides its declaration, whatever the other bounds reach.
            return bounds.contains(.answer(true)) ? [.answer(true)] : bounds
        })
    }

    /// A trait's supertraits as they bear on `Sized`: for each of its declarations, the bounds after its name and on
    /// `Self`, resolved where it is declared, or nil where a configuration may leave the declaration out.
    private struct RustSupertraitNode {
        let declarations: [[RustSizedBound]?]

        /// The traits in the analysis whose answers the trait's answer may wait for.
        var traits: [RustModules.Module] {
            declarations.flatMap { $0 ?? [] }.compactMap { bound in
                if case let .trait(trait) = bound {
                    return trait
                }
                return nil
            }
        }

        /// The trait's answer from the answers known so far of the traits it names, where a trait without one counts
        /// as unknown: true when a bound of every declaration proves `Sized`, false when no bound of any declaration
        /// may, and nil otherwise, as when a bound may or may not, a declaration may be left out, the declarations
        /// disagree, or there are none. More known answers never change a true or false answer.
        func answer(_ known: [RustModules.Module: Bool]) -> Bool? {
            var answers: Set<Bool?> = []
            for declaration in declarations {
                guard let bounds = declaration else {
                    answers.insert(nil)
                    continue
                }
                let proofs = bounds.map { bound in
                    switch bound {
                    case let .answer(answer): answer
                    case let .trait(trait): known[trait]
                    }
                }
                answers.insert(proofs.contains(true) ? true : proofs.contains(nil) ? nil : false)
            }
            guard answers.count == 1, let answer = answers.first else { return nil }
            return answer
        }
    }

    /// The answers of `rustTraitImpliesSized`, by trait and the side it is read from, which give a trait's names
    /// their scope. A trait answers the same wherever a bound names it, so every copy of the type names shares the
    /// answers, from any thread, until the Rust facts change and the type names start afresh. Type names whose facts
    /// are equal have answers that agree, so the answers never make them differ.
    final class RustSupertraitAnswers: Equatable, Sendable {
        private let answers = Mutex<[MemberIndex.Side: [RustModules.Module: Bool?]]>([:])

        /// The trait's answer, or nil when it has none yet.
        func answer(for trait: RustModules.Module, side: MemberIndex.Side) -> Bool?? {
            answers.withLock { $0[side]?[trait] }
        }

        /// Keeps the answers of traits read from `side`.
        func record(_ settled: [(RustModules.Module, Bool?)], side: MemberIndex.Side) {
            answers.withLock { answers in
                for (trait, answer) in settled {
                    answers[side, default: [:]][trait] = .some(answer)
                }
            }
        }

        static func == (_: RustSupertraitAnswers, _: RustSupertraitAnswers) -> Bool {
            true
        }
    }
}
