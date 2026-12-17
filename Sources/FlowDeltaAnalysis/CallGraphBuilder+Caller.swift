import FlowDeltaCore

// MARK: Callables

/// What one side of a callable's body says about its calls.
struct CallerBody {
    let sites: [CallSite]
    let scope: MemberScope
    var family: MemberFamily {
        scope.family
    }

    let isTest: Bool
    /// The names the entity binds, when it makes a bare call.
    let bound: Set<String>
    /// The entity's member reads, when it makes a member call.
    let reads: MemberReads?
    /// The names the entity's file imports, by `MemberIndex.imports(ofPath:side:)`.
    let imports: Set<String>
    let scopedBindings: MemberReceiverBindings?
}

/// One side of a callable whose calls are being resolved, with that side's callables and what its body says.
struct Caller {
    let entity: SourceEntity
    /// The callable's node in the call graph.
    let node: StableID
    let callables: SideCallables
    let body: CallerBody
    /// Where the callable is on its side, which decides the types it can name.
    let scope: MemberScope
    /// Whether a Rust callable in a file that may or may not compile with the caller's, or that is conditional for
    /// it, as the caller's file may compile without it, is none of the candidates
    /// (`RustModules.Index.compatibility(of:with:)`), as where a call is resolved again without them
    /// (`CallResolver.resolveRust(_:for:)`).
    var excludesUncertainFiles = false
    /// Whether a Rust trait impl whose written self type names no known type (`RustAliasedOwner.unknown`) reaches no
    /// receiver's type through that declaration, as where a call is resolved again without such impls
    /// (`CallResolver.resolveRust(_:for:)`).
    var excludesUnknownOwners = false
    /// Where a Rust call is resolved again (`CallResolver.resolveRust(_:for:)`), what records that a candidate in a
    /// file that is conditional for the caller's came up (`PickTally.metConditional`).
    var tally: PickTally?

    init(entity: SourceEntity, node: StableID, callables: SideCallables, body: CallerBody) {
        self.entity = entity
        self.node = node
        self.callables = callables
        self.body = body
        scope = body.scope
    }

    var family: MemberFamily {
        body.family
    }

    var isTest: Bool {
        body.isTest
    }

    func binds(_ name: String, at site: CallSite) -> Bool {
        if let binding = pythonClassBinding(named: name, at: site) {
            return binding.imports(for: name) == nil
        }
        let name = family == .rust ? RustModules.identifier(name) : name
        return body.scopedBindings?.contains(name, at: site.offset) ?? body.bound.contains(name)
    }

    func pythonClassBinding(named name: String, at site: CallSite) -> PythonNamespaceBinding? {
        guard site.pythonComprehensionTargets == nil,
              let scope = callables.pythonClassScopes[entity.id]?.last(where: { $0.range.contains(site.offset) })
        else { return nil }
        if let binding = scope.binding(named: name, at: site.offset) {
            return binding
        }
        if let dot = name.firstIndex(of: "."), scope.binding(named: String(name[..<dot]), at: site.offset) != nil {
            return .opaque
        }
        return nil
    }

    var imports: Set<String> {
        body.imports
    }

    /// What the caller's file's imports say on the caller's side.
    var fileImports: CallImports {
        callables.imports[ExactPath(entity.path)] ?? CallImports()
    }

    /// An import in the caller's lexical scope shadows the file binding, even before its statement executes.
    func imports(binding name: String, at site: CallSite) -> CallImports? {
        guard family == .python else { return fileImports }
        if let binding = pythonClassBinding(named: name, at: site) {
            return binding.imports(for: name)
        }
        var scope: StableID? = entity.id
        while let current = scope {
            let imports = callables.pythonImports[current]?.filter { $0.imports.binds(name) } ?? []
            if !imports.isEmpty {
                return imports.last { $0.offset <= site.offset }?.imports
            }
            scope = callables.encloser[current]
        }
        if callables.modulePythonImports[ExactPath(entity.path)]?.binding(named: name, local: true) == .opaque {
            return nil
        }
        return fileImports
    }

    /// The side's callables of the caller's family with the name, other than those declared inside callables, and
    /// without those in test paths unless the caller is in one. A Rust callable in a file that never compiles with
    /// the caller's, as alternate `mod` items load the one and the other, is none of them
    /// (`RustModules.Index.compatibility(of:with:)`), so each alternate file's calls reach its own callables, and
    /// neither is one in a file that may or may not compile with it, or that is conditional for it, where the caller
    /// excludes those (`excludesUncertainFiles`). A conditional one that it admits is recorded (`tally`), as the
    /// caller may compile without it, where the call may go elsewhere.
    func candidates(named name: String) -> [Callable] {
        let all = callables.byName[family]?[name] ?? []
        let visible = isTest ? all : all.filter { !$0.isTest }
        guard family == .rust, callables.rustModules.hasAlternateFiles else { return visible }
        return visible.filter { callable in
            switch callables.rustModules.compatibility(of: callable.path, with: entity.path) {
            case .compatible:
                return true
            case .conditional:
                guard !excludesUncertainFiles else { return false }
                tally?.metConditional = true
                return true
            case .uncertain:
                return !excludesUncertainFiles
            case .separate:
                return false
            }
        }
    }

    /// The functions with the name declared directly inside the caller or, failing that, inside the nearest
    /// callable around it that declares one.
    func localFunctions(named name: String) -> [Callable] {
        var scope: StableID? = entity.id
        while let current = scope {
            if let found = callables.locals[current]?[name] {
                let classScopes = callables.pythonClassScopes[current] ?? []
                let visible = found.filter { candidate in
                    !classScopes.contains { $0.range.contains(candidate.declarationOffset) }
                }
                if !visible.isEmpty {
                    return visible
                }
            }
            scope = callables.encloser[current]
        }
        return []
    }
}
