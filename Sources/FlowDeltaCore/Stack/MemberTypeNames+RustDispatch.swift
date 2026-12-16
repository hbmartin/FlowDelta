extension MemberTypeNames {
    struct RustBoundScope {
        let module: RustModules.Module
        let scope: MemberScope
        let parameters: Set<String>
        /// The function whose bounds these are, which declares `parameters` with its impl.
        let binder: RustBinder

        var site: RustTypeSite {
            RustTypeSite(module: module, scope: scope, parameters: parameters, binder: binder)
        }
    }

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
        let ownDeclaration = own.implementation.map { own.scope.atRustOffset($0.offset) } ?? own.scope
        let owners = rustTypeOrigins(own.spelling, in: module, from: ownDeclaration, includingTests: true)
            .map(Self.nominalRustOwner)
        guard !owners.isEmpty else {
            return rustUnanalyzedSelfResults(sameForm, own: own, module: module, scope: scope)
        }
        guard let owner = Set(owners).only else { return nil }
        let sameType = sameForm.filter { candidate in
            let resolved = rustTypeOrigins(
                candidate.ownerSpelling,
                in: candidate.module,
                from: candidate.implementation.map { candidate.scope.atRustOffset($0.offset) } ?? candidate.scope,
                includingTests: true
            )
            return Set(resolved.map(Self.nominalRustOwner)) == [owner]
        }
        return rustRankedSelfResults(sameType, own: own, module: module, scope: scope)
    }

    /// An impl for a type outside the analyzed files names its own functions first, then those of impls without
    /// type parameters whose owner resolves to the same type.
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
        let ownDeclaration = own.implementation.map { own.scope.atRustOffset($0.offset) } ?? own.scope
        let sameOwner = candidates.filter {
            guard let header = $0.implementation, header.typeParameters.isEmpty else { return false }
            return rustConcreteArgumentsAgree(
                $0.ownerSpelling,
                own.spelling,
                in: $0.module,
                $0.scope.atRustOffset(header.offset),
                and: module,
                ownDeclaration,
                requiresKnownIdentity: true
            )
        }
        return rustRankedSelfResults(sameOwner, own: own, module: module, scope: scope)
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
        return sameType.filter { candidate in
            guard let trait = candidate.trait else { return false }
            let scopeAtImpl = candidate.implementation.map { candidate.scope.atRustOffset($0.offset) }
            let declaration = scopeAtImpl ?? candidate.scope
            let origins = rustTraitOrigins(trait, in: candidate.module, scope: declaration)
            return origins.count == 1 && rustTraitIsVisible(origins, in: module, scope: scope)
        }
    }

    enum RustApplicability { case applies, different, uncertain }

    private struct ScopedRustBound {
        let predicate: RustModules.ImplBound
        let location: RustBoundScope
    }

    private static func scopedRustBounds(
        implementation: RustModules.ImplHeader?,
        method: Set<RustModules.ImplBound>,
        methodParameters: Set<String>,
        in module: RustModules.Module,
        scope: MemberScope
    ) -> [ScopedRustBound] {
        let parameters = implementation?.typeParameters ?? []
        let binder = RustBinder(scope)
        let header = RustBoundScope(
            module: module,
            scope: implementation.map { scope.atRustOffset($0.offset) } ?? scope,
            parameters: parameters,
            binder: binder
        )
        let body = RustBoundScope(
            module: module, scope: scope, parameters: parameters.union(methodParameters), binder: binder
        )
        return (implementation?.bounds ?? []).map { ScopedRustBound(predicate: $0, location: header) }
            + method.map { ScopedRustBound(predicate: $0, location: body) }
    }

    /// Where the caller's impl writes its type, whose arguments a call fills a candidate's parameters with: the
    /// impl's header, where the impl's generics are in scope but not the method's, so that `impl Wrap<Token>` names
    /// its module's `Token` even in a method with a generic of that name.
    private static func rustReceiverSite(own: RustSelfContext, module: RustModules.Module) -> RustTypeSite {
        RustTypeSite(
            module: module,
            scope: own.implementation.map { own.scope.atRustOffset($0.offset) } ?? own.scope,
            parameters: own.implementation?.typeParameters ?? [],
            binder: RustBinder(own.scope)
        )
    }

    private func rustInherentApplicability(
        _ candidate: RustCallableResult, own: RustSelfContext, module: RustModules.Module
    ) -> RustApplicability {
        let header = candidate.implementation
        let sameImpl = Self.rustIsInEnclosingImpl(candidate, own: own)
        let available = Self.scopedRustBounds(
            implementation: own.implementation,
            method: own.methodBounds,
            methodParameters: own.methodParameters,
            in: module,
            scope: own.scope
        )
        let required = Self.rustArguments(in: RustModules.receiverPointee(candidate.ownerSpelling))
        let supplied = Self.rustArguments(in: RustModules.receiverPointee(own.spelling))
        guard sameImpl || required.count == supplied.count else { return .uncertain }
        var bindings: [String: String] = [:]
        let parameters = header?.typeParameters ?? []
        if sameImpl {
            bindings = Dictionary(uniqueKeysWithValues: parameters.map { ($0, $0) })
        } else {
            for (parameter, actual) in zip(required, supplied) {
                if parameters.contains(parameter) {
                    if let earlier = bindings[parameter], earlier != actual {
                        return .different
                    }
                    bindings[parameter] = actual
                } else {
                    let concrete = rustConcreteArgument(
                        parameter, matches: actual, in: candidate, own: own, module: module
                    )
                    guard concrete == .applies else { return concrete }
                }
            }
        }
        let bounds = Self.scopedRustBounds(
            implementation: sameImpl ? nil : header,
            method: Self.rustCallerBounds(of: candidate),
            methodParameters: parameters.union(candidate.methodParameters),
            in: candidate.module,
            scope: candidate.scope
        )
        let filling = RustSubstitution(types: bindings, site: Self.rustReceiverSite(own: own, module: module))
        if !sameImpl, bindings.contains(where: { parameter, actual in
            !bounds.contains { $0.predicate.subject == parameter && rustIsSized($0, relaxed: true) }
                && rustSizing(actual, own: own, module: module, available: available) == .different
        }) {
            return .different
        }
        var applicability = RustApplicability.applies
        for bound in bounds {
            let result = rustBoundApplicability(bound, filling: filling, available: available, own: own, module: module)
            if result == .different {
                return .different
            }
            if result == .uncertain {
                applicability = .uncertain
            }
        }
        return applicability
    }

    /// The function's own bounds its caller must meet. A bound that names one of the function's type parameters as
    /// a type, such as `K: Borrow<Q>` or `&'a U: IntoIterator`, is met by the call that chooses the parameter.
    private static func rustCallerBounds(of candidate: RustCallableResult) -> Set<RustModules.ImplBound> {
        candidate.methodBounds.filter { bound in
            rustTypeRoots(in: bound.subject).union(rustTypeRoots(in: bound.bound))
                .isDisjoint(with: candidate.methodParameters)
        }
    }

    /// The names that begin a path anywhere in a type or bound: in generic arguments, the type an associated
    /// binding sets, the element of a reference, pointer, tuple, slice or array, or an `Fn` argument or result.
    /// A later path segment, a lifetime, and the name an associated binding or bound sets begin nothing.
    private static func rustTypeRoots(in spelling: String) -> Set<String> {
        let tokens = rustTokens(spelling)
        var roots: Set<String> = []
        for (index, token) in tokens.enumerated() where token.first?.isLetter == true || token.first == "_" {
            let before = tokens[..<index].suffix(2)
            let after = tokens[(index + 1)...].prefix(2)
            guard before.last != "'", !before.elementsEqual([":", ":"]), after.first != "=",
                  after.first != ":" || after.dropFirst().first == ":"
            else { continue }
            roots.insert(RustModules.identifier(String(token)))
        }
        return roots
    }

    /// The words, string literals and single other characters of a spelling, without whitespace.
    private static func rustTokens(_ spelling: String) -> [Substring] {
        func isWord(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_" || character == "#"
        }
        var tokens: [Substring] = []
        var rest = Substring(spelling)
        while let first = rest.first {
            var length = 1
            if first == "\"" {
                var escaped = false
                length += 1 + rest.dropFirst().prefix { character in
                    defer { escaped = !escaped && character == "\\" }
                    return escaped || character != "\""
                }.count
            } else if isWord(first) {
                length = rest.prefix(while: isWord).count
            }
            if !first.isWhitespace {
                tokens.append(rest.prefix(length))
            }
            rest = rest.dropFirst(length)
        }
        return tokens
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

    private func rustBoundApplicability(
        _ required: ScopedRustBound,
        filling: RustSubstitution,
        available: [ScopedRustBound],
        own: RustSelfContext,
        module: RustModules.Module
    ) -> RustApplicability {
        let predicate = required.predicate
        let bound = Self.rustNormalized(predicate.bound)
        if bound.hasPrefix("'") || rustIsSized(required, relaxed: true) {
            return .applies
        }
        if rustIsSized(required, relaxed: false) {
            // A subject the call binds is the caller's type. Any other is written where the bound is, which is where
            // the trait of a projection such as `<T as Side>::Item` resolves.
            if let actual = filling.types[predicate.subject] {
                return rustSizing(Self.rustNormalized(actual), own: own, module: module, available: available)
            }
            return rustSizing(
                Self.rustNormalized(predicate.subject),
                own: own,
                module: module,
                available: available,
                writtenIn: required.location,
                filling: filling
            )
        }
        let mustHave = rustTraitOrigins(bound, in: required.location.module, scope: required.location.scope)
        guard mustHave.count == 1 else {
            let matches = available.contains {
                rustBoundIsWrittenTheSame(required, as: $0, origins: mustHave, filling: filling)
            }
            return matches ? .applies : .uncertain
        }
        let matches = available.contains { entry in
            rustTraitOrigins(entry.predicate.bound, in: entry.location.module, scope: entry.location.scope) == mustHave
                && rustBoundSubjectsAgree(
                    predicate.subject,
                    entry.predicate.subject,
                    declared: required.location,
                    supplied: entry.location,
                    filling: filling
                )
                && rustBoundArgumentsAgree(
                    bound,
                    entry.predicate.bound,
                    declared: required.location,
                    supplied: entry.location,
                    filling: filling
                )
        }
        return matches ? .applies : .uncertain
    }

    /// A bound whose trait has no single origin, such as `Fn(u8)` sugar, a higher-ranked bound, or a trait in a
    /// file outside the analysis, holds when the caller writes it the same way for the same subject and its trait
    /// has the same origins. Without any origin the text means the same only in the same module. Each name the
    /// bound uses as a type must be a type parameter on both sides that the call binds to the caller's parameter of
    /// that name, or a parameter on neither that binds to the same item on both sides. A keyword such as `for` or
    /// `mut` is the same on both sides.
    private func rustBoundIsWrittenTheSame(
        _ required: ScopedRustBound,
        as entry: ScopedRustBound,
        origins: Set<RustTraitOrigin>,
        filling: RustSubstitution
    ) -> Bool {
        let bound = Self.rustNormalized(required.predicate.bound)
        let declared = required.location
        let supplied = entry.location
        guard Self.rustNormalized(entry.predicate.bound) == bound,
              !origins.isEmpty || supplied.module == declared.module,
              rustTraitOrigins(entry.predicate.bound, in: supplied.module, scope: supplied.scope) == origins,
              rustBoundSubjectsAgree(
                  required.predicate.subject,
                  entry.predicate.subject,
                  declared: declared,
                  supplied: supplied,
                  filling: filling
              )
        else { return false }
        return Self.rustTypeRoots(in: bound).allSatisfy { name in
            if Self.rustTypeKeywords.contains(name) {
                return true
            }
            let parameter = declared.parameters.contains(name)
            guard parameter == supplied.parameters.contains(name) else { return false }
            if parameter {
                return filling.types[name].map(Self.rustNormalized) == name
            }
            guard let left = rustLexicalTypeName(name, in: declared.module, scope: declared.scope)
            else { return false }
            return left == rustLexicalTypeName(name, in: supplied.module, scope: supplied.scope)
        }
    }

    /// Whether a bound requires the builtin `Sized`, or with `relaxed`, lifts it. Rust can relax only `Sized`, so any
    /// `?` bound lifts it whatever its name resolves to, as under a glob of a crate outside the analysis.
    private func rustIsSized(_ term: ScopedRustBound, relaxed: Bool) -> Bool {
        let bound = Self.rustNormalized(term.predicate.bound)
        guard bound.hasPrefix("?") == relaxed else { return false }
        if relaxed {
            return true
        }
        let origins = rustTraitOrigins(bound, in: term.location.module, scope: term.location.scope)
        return origins == [.standard(["Sized"])]
    }

    /// Whether `subject`, a type the caller writes in `module`, is `Sized`: a type parameter unless the caller
    /// relaxes it, and `Self` as its impl's type. A trait's default function may run for an unsized `Self`. A
    /// predicate the caller states for `Self`, for the impl's type as written, or for the same associated type
    /// spelled another way, decides before its structure. A type the call fills a parameter with, and `Self`, are
    /// written in the impl's header, where the method's generics are not in scope. A subject that a bound at
    /// `writtenIn` writes, rather than the caller, names the trait of a projection such as `<T as Side>::Item` there,
    /// whose parameters the call fills with the caller's types in `filling`.
    private func rustSizing(
        _ subject: String,
        own: RustSelfContext,
        module: RustModules.Module,
        available: [ScopedRustBound],
        writtenIn location: RustBoundScope? = nil,
        filling: RustSubstitution? = nil
    ) -> RustApplicability {
        let receiver = Self.rustReceiverSite(own: own, module: module)
        let parameters = (own.implementation?.typeParameters ?? []).union(own.methodParameters)
        let site = location == nil || subject == "Self" ? receiver : RustTypeSite(
            module: module, scope: receiver.scope, parameters: parameters, binder: receiver.binder
        )
        // `<T as Walk>::Stride` may name another trait `Walk` where a predicate spells it the same way, so such a
        // projection finds its predicates by the trait they name, below.
        let qualified = Self.rustSizingProjection(subject, isParameter: { _ in false })?.trait != nil
        if !qualified, let stated = rustStatedSizing(of: subject, at: site, in: available) {
            return stated
        }
        let sizing = Dictionary(uniqueKeysWithValues: site.parameters.map { parameter in
            let bounds = available.filter { Self.rustNormalized($0.predicate.subject) == parameter }
            let relaxed = bounds.contains { rustIsSized($0, relaxed: true) }
            let sized = bounds.contains { rustIsSized($0, relaxed: false) }
            return (parameter, relaxed && !sized ? RustApplicability.different : .applies)
        })
        let written = subject == "Self"
            ? Self.rustNormalized(own.spelling) : Self.rustTraitSelfProjection(subject, own: own) ?? subject
        guard written != "Self", subject != "Self" || own.implementation != nil else { return .uncertain }
        if subject == "Self", let stated = rustStatedSizing(of: written, at: site, in: available) {
            return stated
        }
        let bounds = available.map {
            RustSizingBound(
                subject: Self.rustNormalized($0.predicate.subject), bound: $0.predicate.bound, site: $0.location.site
            )
        }
        guard var projection = Self.rustSizingProjection(written, isParameter: { sizing[$0] != nil }) else {
            return rustTypeSizing(written, at: site, parameters: sizing, bounds: bounds)
        }
        if let location, written == subject, projection.trait != nil {
            projection.written = location.site
            projection.substitution = filling
        }
        if let trait = rustProjectionTrait(projection, at: site, bounds: bounds),
           let stated = rustStatedSizing(by: rustPredicates(
               on: projection.sitedBase(at: site),
               projection,
               of: trait,
               own: own,
               available: available,
               bounds: bounds
           ))
        {
            return stated
        }
        return rustProjectionSizing(projection, at: site, parameters: sizing, bounds: bounds)
    }

    /// The caller's predicates on the associated type a projection names as a member of `trait`, however they
    /// spell it: `T::Stride` is `<T as Walk>::Stride` when `Walk` is the one trait bound on `T` that declares
    /// `Stride`, and in a trait's own function, `Self::Stride` is `<Self as Walk>::Stride`. The predicate's owner is
    /// the projection's `base` where each is written, so one module's `Subject<T>` says nothing about another's.
    private func rustPredicates(
        on base: RustSitedType,
        _ projection: RustSizingProjection,
        of trait: RustProjectionTrait,
        own: RustSelfContext,
        available: [ScopedRustBound],
        bounds: [RustSizingBound]
    ) -> [ScopedRustBound] {
        let parameters = (own.implementation?.typeParameters ?? []).union(own.methodParameters)
        return available.filter { entry in
            let subject = Self.rustNormalized(entry.predicate.subject)
            let spelling = Self.rustTraitSelfProjection(subject, own: own) ?? subject
            let site = entry.location.site
            guard let other = Self.rustSizingProjection(spelling, isParameter: parameters.contains),
                  other.member == projection.member,
                  rustIsProjectionBase(RustSitedType(spelling: other.base, site: site), base)
            else { return false }
            return rustProjectionTrait(other, at: site, bounds: bounds).map { rustIsSameTraitInstance($0, trait) }
                ?? false
        }
    }

    /// What the caller's predicates on `subject`, as written at `site`, say about its size: `Sized` proves it, and
    /// `?Sized` lifts it. A predicate is on the subject when it spells it the same way with the same names as
    /// generics where each is written, so a method's generic `Token` is not the `Token` its impl's header names.
    private func rustStatedSizing(
        of subject: String, at site: RustTypeSite, in available: [ScopedRustBound]
    ) -> RustApplicability? {
        let names = Self.rustTypeRoots(in: subject)
        let generics = names.intersection(site.parameters)
        return rustStatedSizing(by: available.filter {
            Self.rustNormalized($0.predicate.subject) == subject && names
                .intersection($0.location.parameters) == generics
        })
    }

    private func rustStatedSizing(by predicates: [ScopedRustBound]) -> RustApplicability? {
        if predicates.contains(where: { rustIsSized($0, relaxed: false) }) {
            return .applies
        }
        if predicates.contains(where: { rustIsSized($0, relaxed: true) }) {
            return .different
        }
        return nil
    }

    static func rustNormalized(_ spelling: String) -> String {
        let syntax = RustTypeSpelling(spelling)
        return syntax.normalized(0 ..< syntax.count)
    }
}

private extension Set {
    var only: Element? {
        count == 1 ? first : nil
    }
}
