extension MemberTypeNames {
    package struct RustCallableLocation: Hashable {
        package let path: String
        package let offset: Int
    }

    package func rustSelfTargets(
        named name: String, in module: RustModules.Module, scope: MemberScope
    ) -> Set<RustCallableLocation> {
        guard let offset = scope.rustOffset, let own = rustSelfContext(at: offset, in: scope.path) else { return [] }
        let candidates = rustResults[RustModules.identifier(name), default: []].filter {
            scope.isTest || !$0.scope.isTest
        }
        return Set((rustSelfResults(candidates, own: own, module: module, scope: scope) ?? []).compactMap {
            guard let offset = $0.scope.rustOffset else { return nil }
            return .init(path: $0.scope.path, offset: offset)
        })
    }

    func rustSelfContext(at offset: Int, in file: String) -> RustSelfContext? {
        rustSelfContexts[file, default: []].filter { $0.body.contains(offset) }.min { $0.body.count < $1.body.count }
    }

    /// Missing candidates allow the caller to try constructor inference. An empty set means lookup was inconclusive.
    func rustSelfResults(
        _ candidates: Set<RustCallableResult>, own: RustSelfContext, module: RustModules.Module, scope: MemberScope
    ) -> Set<RustCallableResult>? {
        let receiver = RustModules.receiverIndirections(own.spelling)
        let sameForm = candidates.filter {
            $0.module.crate == module.crate && !$0.ownerSpelling.isEmpty
                && RustModules.receiverIndirections($0.ownerSpelling) == receiver
        }
        let owners = rustTypeOrigins(own.spelling, in: module, from: own.scope, includingTests: true)
            .map(Self.nominalRustOwner)
        guard !owners.isEmpty else {
            return rustUnanalyzedSelfResults(sameForm, own: own, module: module, scope: scope)
        }
        guard let owner = Set(owners).only else { return nil }
        let sameType = sameForm.filter { candidate in
            let resolved = rustTypeOrigins(
                candidate.ownerSpelling,
                in: candidate.module,
                from: candidate.scope,
                includingTests: true
            )
            return Set(resolved.map(Self.nominalRustOwner)) == [owner]
        }
        return rustRankedSelfResults(sameType, own: own, module: module, scope: scope)
    }

    /// An impl for a type outside the analyzed files names its own functions first, then those of impls without
    /// type parameters for the same written type.
    private func rustUnanalyzedSelfResults(
        _ candidates: Set<RustCallableResult>, own: RustSelfContext, module: RustModules.Module, scope: MemberScope
    ) -> Set<RustCallableResult>? {
        let enclosing = candidates.filter { Self.rustIsInEnclosingImpl($0, own: own) }
        if !enclosing.isEmpty {
            return rustRankedSelfResults(enclosing, own: own, module: module, scope: scope)
        }
        let parameters = own.implementation?.typeParameters ?? []
        let names = own.spelling.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        guard parameters.isDisjoint(with: names) else { return nil }
        let spelling = Self.rustNormalized(own.spelling)
        let sameSpelling = candidates.filter {
            $0.implementation?.typeParameters.isEmpty == true && Self.rustNormalized($0.ownerSpelling) == spelling
        }
        return rustRankedSelfResults(sameSpelling, own: own, module: module, scope: scope)
    }

    private static func rustIsInEnclosingImpl(_ candidate: RustCallableResult, own: RustSelfContext) -> Bool {
        own.implementation != nil && candidate.scope.path == own.scope.path
            && candidate.implementation?.offset == own.implementation?.offset
    }

    /// Inherent functions come first, then the enclosing impl's, then those of traits in scope.
    private func rustRankedSelfResults(
        _ sameType: Set<RustCallableResult>, own: RustSelfContext, module: RustModules.Module, scope: MemberScope
    ) -> Set<RustCallableResult>? {
        guard !sameType.isEmpty else { return nil }
        var inherent: Set<RustCallableResult> = []
        var uncertain = false
        for candidate in sameType where candidate.trait == nil {
            switch rustInherentApplicability(candidate, own: own, module: module) {
            case .applies: inherent.insert(candidate)
            case .uncertain: uncertain = true
            case .different: break
            }
        }
        if uncertain {
            return []
        }
        if !inherent.isEmpty {
            return inherent
        }
        let enclosing = sameType.filter { $0.trait != nil && Self.rustIsInEnclosingImpl($0, own: own) }
        if !enclosing.isEmpty {
            return enclosing
        }
        return sameType.filter {
            guard let trait = $0.trait else { return false }
            let origins = rustTraitOrigins(trait, in: $0.module, scope: $0.scope)
            return rustTraitIsVisible(origins, in: module, scope: scope)
        }
    }

    private enum RustApplicability { case applies, different, uncertain }

    private func rustInherentApplicability(
        _ candidate: RustCallableResult, own: RustSelfContext, module: RustModules.Module
    ) -> RustApplicability {
        let header = candidate.implementation
        let available = (own.implementation?.bounds ?? []).union(own.methodBounds)
        if header != nil, candidate.scope.path == own.scope.path, header?.offset == own.implementation?.offset {
            return rustImplBoundsHold(
                candidate.methodBounds,
                bindings: [:],
                available: available,
                candidate: candidate,
                own: own,
                module: module
            ) ? .applies : .uncertain
        }
        let required = Self.rustArguments(in: RustModules.receiverPointee(candidate.ownerSpelling))
        let supplied = Self.rustArguments(in: RustModules.receiverPointee(own.spelling))
        guard required.count == supplied.count else { return .uncertain }
        var bindings: [String: String] = [:]
        let parameters = header?.typeParameters ?? []
        for (parameter, actual) in zip(required, supplied) {
            if parameters.contains(parameter) {
                if let earlier = bindings[parameter], earlier != actual {
                    return .different
                }
                bindings[parameter] = actual
            } else {
                let concrete = rustConcreteArgument(parameter, matches: actual, in: candidate, own: own, module: module)
                guard concrete == .applies else { return concrete }
            }
        }
        let bounds = (header?.bounds ?? []).union(candidate.methodBounds)
        return rustImplBoundsHold(
            bounds,
            bindings: bindings,
            available: available,
            candidate: candidate,
            own: own,
            module: module
        ) ? .applies : .uncertain
    }

    private func rustConcreteArgument(
        _ expected: String,
        matches actual: String,
        in candidate: RustCallableResult,
        own: RustSelfContext,
        module: RustModules.Module
    ) -> RustApplicability {
        let parameters = candidate.implementation?.typeParameters ?? []
        let identifiers = expected.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        guard parameters.isDisjoint(with: identifiers) else { return .uncertain }
        if own.implementation?.typeParameters.contains(actual) == true {
            return .different
        }
        let agrees = rustConcreteArgumentsAgree(
            expected,
            actual,
            in: candidate.module,
            candidate.scope,
            and: module,
            own.scope
        )
        return agrees ? .applies : .uncertain
    }

    /// `Sized` and lifetime bounds always hold here. Another bound holds when the caller has one for the same
    /// subject that is written the same way, or that names the same single trait.
    private func rustImplBoundsHold(
        _ bounds: Set<RustModules.ImplBound>,
        bindings: [String: String],
        available: Set<RustModules.ImplBound>,
        candidate: RustCallableResult,
        own: RustSelfContext,
        module: RustModules.Module
    ) -> Bool {
        bounds.allSatisfy { requirement in
            let bound = Self.rustNormalized(requirement.bound)
            guard bound != "?Sized", bound != "Sized", !bound.hasPrefix("'") else { return true }
            let subject = Self.rustNormalized(bindings[requirement.subject] ?? requirement.subject)
            let mustHave = rustTraitOrigins(requirement.bound, in: candidate.module, scope: candidate.scope)
            let sameSubject = available.filter { Self.rustNormalized($0.subject) == subject }
            if sameSubject.contains(where: {
                Self.rustNormalized($0.bound) == bound
                    && rustTraitOrigins($0.bound, in: module, scope: own.scope) == mustHave
            }) {
                return true
            }
            let segments = RustModules.pathSegments(requirement.bound)
            guard !segments.isEmpty, segments.allSatisfy(MemberReferences.isIdentifier) else { return false }
            return mustHave.count == 1 && sameSubject.contains {
                RustModules.pathSegments($0.bound).allSatisfy(MemberReferences.isIdentifier)
                    && rustTraitOrigins($0.bound, in: module, scope: own.scope) == mustHave
            }
        }
    }

    private static func rustNormalized(_ spelling: String) -> String {
        let syntax = RustTypeSpelling(spelling)
        return syntax.normalized(0 ..< syntax.count)
    }
}

private extension Set {
    var only: Element? {
        count == 1 ? first : nil
    }
}
