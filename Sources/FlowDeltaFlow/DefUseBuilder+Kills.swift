import FlowDeltaCore

/// Records `DataFlowGraph.kills`.
///
/// A node `k` kills a definition `d` of a local `s` when `k` definitely defines `s` (an assignment, declaration,
/// pattern binding or loop variable, not a possible write such as an `inout` argument or a closure's assignment) and
/// `d` reaches `k` on some path without passing another definite definition of `s`. Because `k` definitely defines
/// `s`, no use after `k` sees `d` through `k`; `k` may still read `d` first, as `total += 1` does. A node never kills
/// itself, and only bindings of locals count: parameters, Go's named results, declared names (`let`, `var`,
/// `const`, `:=`, pattern and catch bindings, and Swift's `var x: Int` without a value) and, in Python, every name the
/// function assigns that a `global` or `nonlocal` statement does not claim. Kills are sorted by definition, killer and
/// symbol, and at most ``limit(nodeCount:)`` are kept.
struct KillRecorder {
    let scopes: BindingScopes
    /// The bindings that are locals of the function, when only some are.
    private(set) var locals: Set<BindingKey>
    let everyBindingIsLocal: Bool
    private(set) var kills: Set<DataFlowKill> = []

    /// `parameters` are the function's parameter bindings; `results` are its named results, which are locals of the
    /// function's own scope.
    init(
        scopes: BindingScopes,
        parameters: some Sequence<BindingKey>,
        results: [String],
        language: SourceLanguage
    ) {
        self.scopes = scopes
        locals = Set(parameters).union(results.map { BindingKey(name: $0, scope: scopes.function) })
        everyBindingIsLocal = language == .python
    }

    /// Bounds the kills one graph records: sixteen per node, and at least 256.
    static func limit(nodeCount: Int) -> Int {
        max(256, nodeCount * 16)
    }

    /// Adds the bindings `facts` declares at `origin` to the locals.
    mutating func declare(_ facts: LexicalFacts, at origin: StableID) {
        for name in facts.declarations {
            locals.insert(BindingKey(name: name, scope: scopes.declaringScope(of: origin)))
        }
    }

    /// Records what the definite definitions in `facts` at `origin` kill, given the definitions reaching `origin`.
    mutating func record(_ facts: LexicalFacts, at origin: StableID, from incoming: DefinitionState) {
        for name in facts.definitions {
            let key = scopes.key(for: name, definedBy: facts, at: origin, in: incoming)
            guard everyBindingIsLocal || locals.contains(key) else { continue }
            for definition in incoming[key, default: []] where definition != origin {
                kills.insert(DataFlowKill(symbol: name, definition: definition, killer: origin))
            }
        }
    }

    func sortedKills(nodeCount: Int) -> [DataFlowKill] {
        let sorted = kills.sorted {
            ($0.definition, $0.killer, $0.symbol) < ($1.definition, $1.killer, $1.symbol)
        }
        return Array(sorted.prefix(Self.limit(nodeCount: nodeCount)))
    }
}

extension BindingScopes {
    /// The binding a definition of `name` at `origin` writes: a new one in the node's scope when it declares the
    /// name, or else the innermost reaching binding, or the function's.
    func key(for name: String, definedBy facts: LexicalFacts, at origin: StableID, in incoming: DefinitionState)
        -> BindingKey
    {
        facts.declarations.contains(name)
            ? BindingKey(name: name, scope: declaringScope(of: origin))
            : innermost(name, in: incoming) ?? BindingKey(name: name, scope: function)
    }
}
