import FlowDeltaCore

/// Resolves the calls in a revision's callables to the callables of its analyzed files, unchanged ones included.
///
/// A call resolves only to a callable of the caller's side (the base for a base body, the target otherwise) and
/// language family (TypeScript and JavaScript are one), and a caller outside test paths never resolves to a callable
/// in one (`SourcePathRole.isTest`): those are dropped before any check that a match is unique. A function declared
/// inside another callable is visible only to bare calls from the callable it is declared in and the callables
/// inside that one. Types compare by their full paths (`MemberIndex.typePath(of:)`), so `Outer.Inner` and
/// `Other.Inner` stay apart, and a callee's type must be one the caller can name where it is
/// (`MemberIndex.canSee(type:in:from:named:)`): in Swift, of the modules that declare the type, its own module's or
/// the only one its file imports; in TypeScript, JavaScript and Python, one in its own file or one that an import
/// names; in Go, one in its own Go package, with test declarations visible only from test files.
///
/// A **member call** `x.N()` resolves by what `MemberReader` says its receiver is:
/// - a type `T` (`self`, a type name or alias, a constructor call, or a call that declares its result): the callable
///   `N` of the type `T` names from the caller (`MemberIndex.resolve(type:in:)`), as `.receiver`. A Swift receiver
///   such as `Outer.Inner` names that path.
/// - a variable `v`: the callable `N` of the type named after `v`, such as `Cart` for `cart`, as `.receiver`; when
///   no type is named after `v`, the callable `N` of the only type that declares a member `N` on either side
///   (`MemberIndex.typePaths(declaring:family:includingTests:)`), unless
///   the callable is the caller itself or `N` is a common name (`isCommonCallName`) and the call does not pass one
///   argument for each of the callable's parameters by its label, one of them telling what it is
///   (`CallParameters.names(_:)`), as `.name`.
/// - a Go package or Python module the file imports, by its name or an alias: the free function `N` in a directory
///   (Go) or file (Python) of that name, as `.direct`.
/// - a Swift implicit member, `super`, a subscript, an unknown call result or anything else: the external node.
///
/// A **bare call** `N()` resolves to a function declared inside the caller, or around it, as `.direct`. Otherwise a
/// name the caller binds (a parameter, a name in its declaration header, or a local binding) calls the external
/// node. Otherwise, in Swift, the callable `N` of the caller's innermost type that has one, as `.receiver`, and then
/// a free function `N` in the caller's module or a module its file imports, as `.direct`; in Python a free function
/// `N` in the same file or, when the file imports `N` with `from m import N`, in the file or package `__init__.py`
/// that `m` names, else the external node; in TypeScript and JavaScript a free
/// function `N` in the same file or, when the file imports `N` by a relative specifier, in the file that specifier
/// names; in Go a free function `N` in the same Go package, with test declarations visible only from test files.
///
/// A callable takes part only when it can take the call's arguments: in Swift by their labels, defaults, variadics
/// and trailing closures, and in Go by their count (`CallParameters`). A call that still matches more than one
/// callable, or none, calls the external node of its name.
struct CallResolver {
    typealias Callee = CallGraphBuilder.Callee
    typealias Resolved = (node: StableID, resolution: CallResolution)

    let index: MemberIndex
    let base: SideCallables
    let target: SideCallables
    /// Counts the candidates that each match admits, where a Rust call is resolved again (`resolveRust(_:for:)`).
    var tally: PickTally?

    init(
        files: [FileFlowDelta],
        callables: [(change: EntityChange, node: StableID)],
        pythonImports: RevisionPythonImports
    ) {
        let index = MemberIndex(files: files)
        self.index = index
        var olds: [(entity: SourceEntity, node: StableID)] = []
        var news: [(entity: SourceEntity, node: StableID)] = []
        for (change, node) in callables {
            change.old.map { olds.append(($0, node)) }
            change.new.map { news.append(($0, node)) }
        }
        base = SideCallables(
            olds,
            snapshots: files.compactMap(\.comparison.old),
            modulePythonImports: pythonImports.base,
            index: index,
            side: .base
        )
        target = SideCallables(
            news,
            snapshots: files.compactMap(\.comparison.new),
            modulePythonImports: pythonImports.target,
            index: index,
            side: .target
        )
    }

    /// Where each call in a callable change's base and target bodies goes, in source order. Identical bodies
    /// share their syntax scan, while receiver and import evidence always comes from the side being resolved.
    func callees(of change: EntityChange, node: StableID) -> (base: [Callee], target: [Callee]) {
        let after = change.new.flatMap { body(of: $0, side: .target) }
        var before: CallerBody?
        if let old = change.old {
            let shared = change.new.flatMap { syntaxMatches(old, $0) ? after : nil }
            before = body(of: old, side: .base, sharingSyntaxWith: shared)
        }
        return (
            change.old.flatMap { old in
                before.map { callees(in: Caller(entity: old, node: node, callables: base, body: $0)) }
            } ?? [],
            change.new.flatMap { new in
                after.map { callees(in: Caller(entity: new, node: node, callables: target, body: $0)) }
            } ?? []
        )
    }

    /// What one side of a callable's body says about its calls, or nil when its language is unknown.
    private func body(
        of entity: SourceEntity, side: MemberIndex.Side, sharingSyntaxWith shared: CallerBody? = nil
    ) -> CallerBody? {
        guard let language = SourceLanguage(path: entity.path) else { return nil }
        let sites: [CallSite]
        let bound: Set<String>
        if let shared {
            sites = shared.sites
            bound = shared.bound
        } else {
            let returnType = MemberReader.declaredResultType(of: entity, language: language)
            sites = CallGraphBuilder.callSites(in: entity.body, language: language, returnType: returnType)
            bound = Self.callerBindings(of: entity, language: language, hasCalls: !sites.isEmpty)
        }
        let reads = sites.contains(where: \.isMember) ? index.reads(of: entity, side: side) : nil
        let scope = index.scope(of: entity, family: MemberFamily(language), side: side)
        return CallerBody(
            sites: sites,
            scope: scope,
            isTest: scope.isTest,
            bound: bound,
            reads: reads,
            imports: index.imports(ofPath: entity.path, side: side),
            scopedBindings: (language == .go || language == .rust) && !sites.isEmpty
                ? reads?.bindings ?? MemberReceiverBindings(
                    entity: entity,
                    language: language,
                    typeNames: index.typeNames(on: side),
                    goImports: index.imports(ofPath: entity.path, side: side)
                )
                : nil
        )
    }

    private func syntaxMatches(_ old: SourceEntity, _ new: SourceEntity) -> Bool {
        ExactPath.isSame(old.path, as: new.path) && old.kind == new.kind && old.resolvedContainerPath == new
            .resolvedContainerPath
            && old.declarationHeader == new.declarationHeader && old.parameterNames == new.parameterNames
            && old.body.text == new.body.text && old.body.range.start == new.body.range.start
    }

    private static func callerBindings(of entity: SourceEntity, language: SourceLanguage, hasCalls: Bool)
        -> Set<String>
    {
        guard hasCalls else { return [] }
        let parameters = boundNames(of: entity, language: language)
        guard language != .swift, language != .go, language != .rust else { return parameters }
        return parameters.union(localBindings(in: entity.body, language: language))
    }

    /// Where each call in one side of a callable's body goes.
    private func callees(in caller: Caller) -> [Callee] {
        caller.body.sites.compactMap { site in
            if let name = site.goTypeIndex, caller.binds(name, at: site) {
                return nil
            }
            let resolved = caller.family == .rust ? resolveRust(site, for: caller) : resolve(site, for: caller)
            return resolved.map { .node($0.node, $0.resolution) } ?? .external(site.name)
        }
    }

    /// Where one call goes, by its shape.
    func resolve(_ site: CallSite, for caller: Caller) -> Resolved? {
        switch site.shape {
        case .bare: resolveBare(site, for: caller)
        case let .member(offset, operand): resolveMember(site, at: offset, operand: operand, for: caller)
        case .implicitMember: site.expectedType.flatMap { resolveType($0, site: site, for: caller, isStatic: true) }
        }
    }

    /// The names a caller binds, which a bare call then calls rather than a callable of the same name.
    static func boundNames(of entity: SourceEntity, language: SourceLanguage) -> Set<String> {
        if language != .swift {
            return Set(entity.parameterNames ?? [])
        }
        return MemberImplicitReads.boundNames(of: entity, language: language)
    }

    // MARK: Bare calls

    private func resolveBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        guard site.pythonComprehensionTargets?.contains(site.name) != true else { return nil }
        if let binding = caller.pythonClassBinding(named: site.name, at: site) {
            switch binding {
            case let .function(offset):
                let matches = caller.callables.locals[caller.entity.id]?[site.name] ?? []
                return pick(matches.filter { $0.declarationOffset == offset }, for: site, as: .direct)
            case .imported:
                return resolvePythonBare(site, for: caller)
            case .opaque:
                return nil
            }
        }
        let local = caller.localFunctions(named: site.name)
        if !local.isEmpty {
            return pick(local, for: site, as: .direct)
        }
        guard !caller.binds(site.name, at: site) else { return nil }
        switch caller.family {
        case .swift:
            return resolveSwiftBare(site, for: caller)
        case .go:
            let free = caller.candidates(named: site.name)
                .filter { $0.isFree && index.canSeeGoDeclaration(in: $0.path, from: caller.scope) }
            return pick(free, for: site, as: .direct)
        case .python:
            return resolvePythonBare(site, for: caller)
        case .script:
            return resolveScriptBare(site, for: caller)
        case .rust:
            return resolveRustBare(site, for: caller)
        }
    }

    /// A Swift bare call: a callable of the innermost type around the caller that has one, or else a free function
    /// in the caller's module or a module its file imports. A path outside a SwiftPM layout has no module, and sees
    /// every free function.
    private func resolveSwiftBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        let named = caller.candidates(named: site.name)
        let scope = caller.scope.typePath
        for length in stride(from: scope.count, to: 0, by: -1) {
            let owner = Array(scope.prefix(length))
            let members = named.filter {
                $0.containerPath == owner && index.canSee(type: owner, in: $0.path, from: caller.scope)
            }
            if !members.isEmpty {
                return pick(members, for: site, as: .receiver)
            }
        }
        let module = MemberIndex.swiftModule(ofPath: caller.entity.path)
        let free = named.filter { callable in
            guard callable.isFree else { return false }
            guard let module, let other = MemberIndex.swiftModule(ofPath: callable.path), other != module else {
                return true
            }
            return caller.imports.contains(other)
        }
        return pick(free, for: site, as: .direct)
    }

    /// A TypeScript or JavaScript bare call: a free function in the caller's file or, for an imported name, the
    /// function it names in the file a relative specifier names.
    private func resolveScriptBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        let imports = caller.fileImports
        guard let binding = imports.scriptBindings[site.name] else {
            let free = caller.candidates(named: site.name).filter {
                $0.isFree && ExactPath.isSame($0.path, as: caller.entity.path)
            }
            return pick(free, for: site, as: .direct)
        }
        guard let modules = caller.callables.unambiguousScriptStems(binding.module, importedBy: caller.entity.path)
        else { return nil }
        let targets = binding.kind == .esModule || binding.kind == .typeOnly
            ? modules.flatMap { Array(caller.callables.scriptModulesByStem[$0] ?? [:]) }
            : caller.callables.requireModules(binding.module, importedBy: caller.entity.path)
        let free = targets.flatMap { path, facts -> [Callable] in
            let target: ScriptModuleFacts.ExportTarget? = switch binding.kind {
            case .wholeRequire:
                facts.commonJSRoot
            case .requireProperty, .destructuredRequire:
                binding.name.flatMap { name in
                    if facts.hasCommonJSWrites {
                        return facts.commonJSPropertyTargets[name]
                    }
                    return facts.runtimeLocalExports[name].map { ScriptModuleFacts.ExportTarget(name: $0) }
                }
            case .esModule:
                binding.name.flatMap { name in
                    (facts.localExports[name] ?? (name == "default" ? nil : name))
                        .map { ScriptModuleFacts.ExportTarget(name: $0) }
                }
            case .typeOnly:
                nil
            }
            return target.map { scriptExportCandidates($0, in: path, for: caller) } ?? []
        }
        return pick(free, for: site, as: .direct)
    }

    private func scriptExportCandidates(
        _ target: ScriptModuleFacts.ExportTarget, in path: String, for caller: Caller
    ) -> [Callable] {
        if let offset = target.declarationOffset {
            guard let found = caller.callables.scriptFunctionsByOffset[ExactPath(path)]?[offset],
                  caller.isTest || !found.isTest
            else { return [] }
            return [found]
        }
        return caller.candidates(named: target.name).filter { $0.isFree && ExactPath.isSame($0.path, as: path) }
    }

    /// A Python bare call: a free function in the caller's file or, for a name that `from … import` brings in, the
    /// function it names in the module's file or package `__init__.py`.
    private func resolvePythonBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        guard let imports = caller.imports(binding: site.name, at: site) else { return nil }
        guard let origin = imports.origins[site.name] else {
            guard !imports.binds(site.name) else { return nil }
            let binding = caller.callables.modulePythonImports[ExactPath(caller.entity.path)]?.binding(
                named: site.name,
                local: true
            )
            let free = caller.candidates(named: site.name).filter { callee in
                guard callee.isFree, ExactPath.isSame(callee.path, as: caller.entity.path) else { return false }
                if case let .function(offset) = binding {
                    return callee.declarationOffset == offset
                }
                return true
            }
            return pick(free, for: site, as: .direct)
        }
        return resolvePythonImportedFunction(origin.name, module: origin.specifier, site: site, for: caller)
    }

    private func resolvePythonImportedFunction(
        _ name: String, module: String, site: CallSite, for caller: Caller
    ) -> Resolved? {
        var origin = caller.scope
        var module = module
        var symbol = name
        var visited: Set<MemberScope> = []
        while true {
            let paths = index.pythonModulePaths(module, from: origin)
            guard paths.count == 1, let path = paths.first else { return nil }
            let definition = MemberScope(path: path, family: .python, side: caller.scope.side, typePath: [symbol])
            guard visited.insert(definition).inserted else { return nil }
            let free = caller.candidates(named: symbol).filter { $0.isFree && ExactPath.isSame($0.path, as: path) }
            guard let namespace = caller.callables.modulePythonImports[ExactPath(path)], namespace.isAvailable else {
                return pick(free, for: site, as: .direct)
            }
            switch namespace.binding(named: symbol) {
            case let .function(offset):
                return pick(free.filter { $0.declarationOffset == offset }, for: site, as: .direct)
            case let .imported(resolved?, _):
                origin = definition
                module = resolved.specifier
                symbol = resolved.name
            default:
                return nil
            }
        }
    }
}

extension CallResolver {
    // MARK: Member calls

    private func resolveMember(_ site: CallSite, at offset: Int, operand: String?, for caller: Caller) -> Resolved? {
        let isComprehensionTarget = operand.map {
            site.pythonComprehensionTargets?.contains(String($0.prefix { $0 != "." })) == true
        } ?? false
        if let operand, !isComprehensionTarget, let binding = caller.pythonClassBinding(named: operand, at: site) {
            guard case .imported = binding else { return nil }
            return resolveModule(operand, site: site, for: caller)
        }
        if caller.family == .rust, site.isRustPath, let operand {
            return resolveRustPath(operand, site: site, for: caller)
        }
        guard let receiver = caller.body.reads?.receiverAt[offset] else { return nil }
        if case let .rustResult(result) = receiver {
            return resolveRustReceiver(
                rustReceiverOrigins(index.rustResultOrigins(result, from: caller.scope), for: caller),
                indirections: result.indirections,
                written: result.site,
                site: site,
                for: caller
            )
        }
        return resolveReceiver(
            receiver, site: site, operand: operand, canResolveModule: !isComprehensionTarget, for: caller
        )
    }

    private func resolveReceiver(
        _ receiver: MemberReceiver, site: CallSite, operand: String?, canResolveModule: Bool, for caller: Caller
    ) -> Resolved? {
        switch receiver {
        case let .owner(path):
            let form = caller.family == .rust ? rustOwnerForm(operand: operand, for: caller) : (nil, false)
            let receiver = RustDotReceiver(indirections: form.0, isPinned: form.1)
            return resolveTypePath(path, written: nil, site: site, for: caller, rust: receiver)
        case let .pythonImportedType(imported):
            return resolvePythonImportedReceiver(
                imported, site: site, operand: operand, canResolveModule: canResolveModule, for: caller
            )
        case let .propertyType(declaration):
            return resolvePropertyType(declaration, site: site, for: caller)
        case let .scriptImportedType(declaration, isStatic):
            return resolvePropertyType(declaration, site: site, for: caller, isStatic: isStatic)
        case let .scriptType(type, isStatic):
            return resolveType(Self.typeName(type, operand: operand), site: site, for: caller, isStatic: isStatic)
        case let .scriptLocalClass(local, isStatic):
            let methods = caller.callables.scriptLocalMethods[local]?[site.name] ?? []
            return pick(methods.filter { $0.isStatic == isStatic }, for: site, as: .receiver)
        case let .type(type):
            if caller.family == .rust {
                return resolveRustWrittenReceiver(type, operand: operand, site: site, for: caller)
            }
            return resolveType(Self.typeName(type, operand: operand), site: site, for: caller)
        case let .variable(variable):
            return resolveVariableReceiver(
                variable, site: site, operand: operand, canResolveModule: canResolveModule, for: caller
            )
        case .weakLocal:
            return resolveGoMemberHint(site, for: caller)
        case .opaque:
            return canResolveModule ? resolveModule(operand, site: site, for: caller) : nil
        case .implicit, .rustResult:
            return nil
        }
    }

    private func resolveVariableReceiver(
        _ variable: String, site: CallSite, operand: String?, canResolveModule: Bool, for caller: Caller
    ) -> Resolved? {
        if let operand, canResolveModule, !caller.binds(variable, at: site),
           caller.family != .python || caller.body.reads?.bindings.contains(variable, at: site.offset) != true,
           let imported = caller.imports(binding: operand, at: site),
           imported.aliases[operand] != nil
        {
            return resolveModule(operand, site: site, for: caller)
        }
        return resolveVariable(variable, site: site, for: caller)
    }

    private func resolvePythonImportedReceiver(
        _ imported: PythonReceiverImport, site: CallSite, operand: String?, canResolveModule: Bool, for caller: Caller
    ) -> Resolved? {
        if let declaration = index.pythonImportedScope(imported, from: caller.scope) {
            guard !index.pythonClassShadows(site.name, in: declaration) else { return nil }
            if ExactPath.isSame(declaration.path, as: caller.entity.path),
               let range = index.pythonLocalClassBody(imported, side: caller.scope.side)
            {
                let localMethods = (caller.callables.locals[caller.entity.id]?[site.name] ?? []).filter {
                    ExactPath.isSame($0.path, as: declaration.path) && $0.containerPath == declaration.typePath
                        && range.contains($0.declarationOffset)
                        && index.pythonMethodIsEffective(site.name, at: $0.declarationOffset, in: declaration)
                }
                if !localMethods.isEmpty {
                    return pick(localMethods, for: site, as: .receiver)
                }
            }
            if let found = resolvePropertyType(declaration, site: site, for: caller) {
                return found
            }
            if let owner = index.pythonInheritedOwner(of: site.name, declaration: declaration, from: caller.scope),
               owner != declaration
            {
                return resolvePropertyType(owner, site: site, for: caller)
            }
            return nil
        }
        return imported.classOnly && !imported.isLocalClass && canResolveModule
            ? resolveModule(operand, site: site, for: caller) : nil
    }

    private func resolvePropertyType(
        _ declaration: MemberScope, site: CallSite, for caller: Caller, isStatic: Bool = false
    ) -> Resolved? {
        let owner = declaration.family == .go
            ? index.goMemberOwner(site.name, receiver: declaration.typePath, scope: declaration)
            : declaration.typePath
        let members = caller.candidates(named: site.name).filter {
            $0.containerPath == owner && index.sameUnit(path: $0.path, as: declaration)
                && (declaration.family != .script || $0.isStatic == isStatic)
                && (declaration.family != .python
                    || index.pythonMethodIsEffective(site.name, at: $0.declarationOffset, in: declaration))
        }
        return pick(members, for: site, as: .receiver)
    }

    /// A receiver type's name without generic arguments, or a Swift receiver's dotted type name that ends in it, such
    /// as `Outer.Inner` for the type `Inner` read from `Outer.Inner.make()`.
    private static func typeName(_ type: String, operand: String?) -> String {
        let name = type.split(separator: ".").map { $0.prefix { $0 != "<" } }.joined(separator: ".")
        guard let operand, operand.hasSuffix("." + name) else { return name }
        return operand
    }

    /// The callable of the type that the name, as the caller writes it, means where the caller is.
    func resolveType(
        _ name: String, site: CallSite, for caller: Caller, isStatic: Bool? = nil
    ) -> Resolved? {
        if caller.family == .rust {
            return resolveRustWrittenReceiver(name, site: site, for: caller)
        }
        guard let path = index.resolve(type: name, in: caller.scope.atRustOffset(site.offset)) else { return nil }
        if caller.family == .go {
            guard let owner = index.goMemberOwner(site.name, receiver: path, scope: caller.scope) else { return nil }
            return resolveTypePath(owner, written: name, site: site, for: caller, isStatic: isStatic)
        }
        return resolveTypePath(path, written: name, site: site, for: caller, isStatic: isStatic)
    }

    func resolveTypePath(
        _ path: [String],
        written name: String?,
        site: CallSite,
        for caller: Caller,
        isStatic: Bool? = nil,
        rust receiver: RustDotReceiver = .init()
    ) -> Resolved? {
        let base: [String]? = caller.family == .rust ? path.last
            .map { Array(path.dropLast()) + [RustModules.typeStem($0)] } : nil
        let members = caller.candidates(named: site.name).filter { callable in
            (callable.containerPath == path || callable.containerPath == base
                || rustIncludes(callable, at: path, receiver: receiver, for: caller))
                && (isStatic == nil || isStatic == callable.isStatic)
                && (rustReaches(callable, at: path, receiver: receiver, for: caller)
                    ?? index.canSee(
                        type: callable.containerPath,
                        in: callable.path,
                        from: caller.scope.atRustOffset(site.offset),
                        named: name
                    ))
                && pythonMethodIsEffective(callable, named: site.name, for: caller)
        }
        guard caller.family == .rust else {
            return pick(members, for: site, as: .receiver)
        }
        let reaching = rustReceiver(receiver, reaching: members, at: path, for: caller)
        let eligible = rustEligible(members, site: site, for: caller, receiver: reaching)
        let impls = rustImpls(eligible, receiver: receiver.indirections, isPinned: receiver.isPinned)
        let exact = impls.filter { $0.containerPath == path }
        return pick(receiver.indirections == nil || exact.isEmpty ? impls : exact, for: site, as: .receiver)
    }

    /// The callable of the type named after the variable, or else of the only type that declares the member.
    private func resolveVariable(_ variable: String, site: CallSite, for caller: Caller) -> Resolved? {
        guard caller.family != .go else { return nil }
        // A variable named after a type is that type, which may have no such callable.
        let type = variable.prefix(1).uppercased() + variable.dropFirst()
        if caller.family == .rust {
            let origins = index.rustTypeOriginsByModule(type, in: caller.scope.atRustOffset(site.offset))
            if origins.values.contains(where: { !$0.isEmpty }) {
                return resolveRustReceiver(origins, indirections: nil, site: site, for: caller)
            }
        }
        if index.resolve(type: type, in: caller.scope) != nil {
            return resolveType(type, site: site, for: caller, isStatic: caller.family == .script ? false : nil)
        }
        // A common name says nothing by itself, unless the call names the callable's every parameter by its label and
        // one of those labels tells what its argument is.
        let isCommon = Self.isCommonCallName(site.name, family: caller.family)
        guard !isCommon || site.labels?.namesSomeArgument == true else { return nil }
        // Full paths keep `A.State` and `B.State` apart even when only one of them declares a callable of the name,
        // and a caller outside tests ignores the types that only test paths declare.
        let declaring = index.typePaths(declaring: site.name, family: caller.family, includingTests: caller.isTest)
        guard declaring.count == 1, let only = declaring.first else { return nil }
        let visible = caller.candidates(named: site.name).filter { callable in
            callable.containerPath == only && (caller.family != .script || !callable.isStatic)
                && index.canSee(type: only, in: callable.path, from: caller.scope)
                && pythonMethodIsEffective(callable, named: site.name, for: caller)
        }
        let members = caller.family == .rust ? rustEligible(visible, site: site, for: caller) : visible
        // A method calling its own name through a variable calls another type's method.
        guard let resolved = pick(members, for: site, as: .name), resolved.node != caller.node,
              !isCommon || members.allSatisfy({ $0.parameters?.names(site) == true })
        else { return nil }
        return resolved
    }

    private func pythonMethodIsEffective(_ callable: Callable, named name: String, for caller: Caller) -> Bool {
        guard caller.family == .python else { return true }
        let declaration = MemberScope(
            path: callable.path, family: .python, side: caller.scope.side, typePath: callable.containerPath
        )
        return index.pythonMethodIsEffective(name, at: callable.declarationOffset, in: declaration)
    }

    /// The only method of the name that a local of unknown type, in Go or Rust, can call.
    private func resolveGoMemberHint(_ site: CallSite, for caller: Caller) -> Resolved? {
        guard caller.family == .go || caller.family == .rust, !Self.isCommonCallName(site.name, family: caller.family)
        else { return nil }
        let visible = caller.candidates(named: site.name).filter {
            !$0.containerPath.isEmpty && $0.node != caller.node
                && (caller.family == .go ? index.canSeeGoDeclaration(in: $0.path, from: caller.scope)
                    : index.canSeeRustDeclaration(in: $0.path, from: caller.scope, type: $0.containerPath))
        }
        let members = caller.family == .rust ? rustEligible(visible, site: site, for: caller) : visible
        guard members.count == 1 else { return nil }
        return pick(members, for: site, as: .name)
    }

    /// A Go package's or Python module's free function, through the name or alias the file imports it by.
    private func resolveModule(_ operand: String?, site: CallSite, for caller: Caller) -> Resolved? {
        guard let operand, !caller.binds(operand, at: site),
              let imports = caller.imports(binding: operand, at: site), let module = imports.aliases[operand]
        else { return nil }
        let matches: (String) -> Bool
        switch caller.family {
        case .go:
            matches = { caller.callables.goPackagePaths[ExactPath($0)] == module }
        case .python:
            return resolvePythonImportedFunction(site.name, module: module, site: site, for: caller)
        case .script:
            guard let modules = caller.callables.unambiguousScriptStems(module, importedBy: caller.entity.path)
            else { return nil }
            if imports.scriptBindings[operand]?.kind == .wholeRequire {
                let targets = caller.callables.requireModules(module, importedBy: caller.entity.path)
                let candidates = targets.flatMap { path, facts in
                    facts.commonJSMember(site.name).map {
                        scriptExportCandidates($0, in: path, for: caller)
                    } ?? []
                }
                return pick(candidates, for: site, as: .direct)
            }
            matches = { modules.contains(MemberImports.scriptStem(of: $0)) }
        case .swift, .rust:
            return nil
        }
        let functions = caller.candidates(named: site.name).filter { callable in
            callable.isFree && matches(callable.path)
        }
        return pick(functions, for: site, as: .direct)
    }

    // MARK: Matching

    /// The only callable among the matches that can take the call's arguments; nil when none or several can.
    func pick(_ matches: [Callable], for site: CallSite, as resolution: CallResolution) -> Resolved? {
        let admitted = matches.filter { $0.parameters?.admit(site) ?? true }
        tally?.admitted += admitted.count
        let nodes = Set(admitted.map(\.node))
        if nodes.count == 1, let only = nodes.first {
            return (only, resolution)
        }
        if resolution == .receiver {
            let requirements = admitted.filter(\.isSwiftProtocolRequirement)
            if requirements.count == 1, let requirement = requirements.first,
               let signature = requirement.swiftRequirementSignature,
               admitted.allSatisfy({
                   $0.containerPath == requirement.containerPath && $0.swiftRequirementSignature == signature
                       && MemberIndex.swiftModule(ofPath: $0.path) == MemberIndex.swiftModule(ofPath: requirement.path)
               })
            {
                return (requirement.node, resolution)
            }
        }
        return nil
    }

    /// The directory of a path, or the empty string at the top level.
    static func directory(of path: String) -> Substring {
        path.lastIndex(of: "/").map { path[..<$0] } ?? ""
    }
}
