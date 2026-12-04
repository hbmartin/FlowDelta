/// The execution paths a function's change added, removed, retargeted or modified.
///
/// **Input.** Pass a function delta as a review shows it: filtered with `FlowNoiseFilter.apply`, or taken from a
/// report filtered the same way. Unfiltered formatting changes count as changes and make their paths modified.
///
/// **Paths.** Each graph is cut at its back edges and irreducible edges, as Ball–Larus cut them. A path runs from the
/// entry, or from a node such an edge enters (a loop header), to the exit, the error exit, a node with no way out, or
/// a cut edge, which it ends with. Paths come from syntax alone, so some may be infeasible.
///
/// **Changed paths.** A node changed when its delta is added, removed or modified, and an edge when its edge delta
/// is; affected nodes do not count. Only paths that pass a change are searched: the search follows an edge only when
/// a change lies on it or after it, or the path already passed one. The old graph gives old paths and the new graph
/// new ones. Both use `FlowNodeDelta` IDs, so their signatures compare across graphs.
///
/// **Kinds.** Old and new paths pair in three rounds, each pairing an old and a new path that are still unpaired, in
/// search order:
/// 1. Same decisions (equal `FlowPathSignature` up to how branches compare) and the same end.
/// 2. Same decisions.
/// 3. Same end and the same *shared* decisions, which leave out decisions at nodes that do not decide in both graphs:
///    an added `guard`, or a `try` that became a condition, where before only its throw was a decision.
///
/// Two paths end the same way when their terminals have the same kind and loop header (`FlowPathTerminal.endsLike`).
/// The last statement does not count, but in the first and third rounds, paths that also share their last statement
/// pair first. A pair from the second round whose ends differ is `retargeted`; any other pair is `modified`, so a
/// path that gains or loses a statement at its end is modified. A new path left unpaired is `added`, and an old one
/// `removed`. Branches compare by the edge delta that pairs the two edges, or by edge kind and label when either edge
/// is unpaired; sibling edges that share a kind and label also compare by target, then by order.
///
/// **Order and limits.** Changes are ordered added, removed, retargeted, modified, then by search order: the search
/// starts at the entry and then each loop header in topological order, and follows edges by their target's source
/// order and then edge ID. At most `FlowPathOptions.maximumPathChanges` changes are kept, and `changeCounts` counts
/// them all. The search follows at most `maximumSearchSteps` edges for the function: the new graph searches first
/// with half, and the old graph may use what is left. Hitting either limit sets `truncated` and adds a
/// `resourceLimit` diagnostic.
public struct FlowPathDelta: Codable, Hashable, Sendable, Identifiable {
    /// The function delta's ID.
    public let id: StableID
    /// The function delta's display name.
    public let displayName: String
    /// The repository-relative path of the function's file.
    public let path: String
    /// The entity's ID, which distinguishes overloads sharing a function delta ID. Nil in older reports.
    public let entityID: StableID?
    /// The path changes listed, at most `FlowPathOptions.maximumPathChanges`.
    public let paths: [FlowPathChange]
    public let pathCounts: FlowPathCounts
    /// How many path changes of each kind the search found, including any the limit left out of `paths`.
    public let changeCounts: FlowPathChangeCounts
    /// Whether a limit left changed paths out.
    public let truncated: Bool
    public let diagnostics: [FlowPathDiagnostic]

    /// `changeCounts` defaults to the counts of `paths`.
    public init(
        id: StableID,
        displayName: String,
        path: String,
        paths: [FlowPathChange],
        pathCounts: FlowPathCounts,
        changeCounts: FlowPathChangeCounts? = nil,
        truncated: Bool = false,
        diagnostics: [FlowPathDiagnostic] = []
    ) {
        self.init(
            id: id,
            displayName: displayName,
            path: path,
            paths: paths,
            pathCounts: pathCounts,
            changeCounts: changeCounts,
            truncated: truncated,
            diagnostics: diagnostics,
            entityID: nil
        )
    }

    private init(
        id: StableID,
        displayName: String,
        path: String,
        paths: [FlowPathChange],
        pathCounts: FlowPathCounts,
        changeCounts: FlowPathChangeCounts?,
        truncated: Bool = false,
        diagnostics: [FlowPathDiagnostic] = [],
        entityID: StableID?
    ) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.entityID = entityID
        self.paths = paths
        self.pathCounts = pathCounts
        self.changeCounts = changeCounts ?? FlowPathChangeCounts(paths.map(\.kind))
        self.truncated = truncated
        self.diagnostics = diagnostics
    }

    /// The changed paths of `function`, which should already be noise-filtered.
    public init(function: FunctionFlowDelta, options: FlowPathOptions = .init()) {
        let lookup = FlowPathDeltaLookup(function)
        let oldGraph = function.oldGraph.map { FlowPathGraph($0, side: .old, lookup: lookup) }
        let newGraph = function.newGraph.map { FlowPathGraph($0, side: .new, lookup: lookup) }
        let budget = max(0, options.maximumSearchSteps)
        let newSearch = newGraph.map { FlowPathSearch(graph: $0, budget: oldGraph == nil ? budget : budget / 2) }
        let oldSearch = oldGraph.map { FlowPathSearch(graph: $0, budget: budget - (newSearch?.steps ?? 0)) }
        let matcher = FlowPathMatcher(functionID: function.id, old: oldSearch, new: newSearch)
        let changes = matcher.changes()
        let limit = max(0, options.maximumPathChanges)
        var diagnostics: [FlowPathDiagnostic] = []
        if oldGraph == nil, newGraph == nil {
            diagnostics.append(FlowPathDiagnostic(
                code: .missingGraph,
                message: "\(function.displayName) has no flow graph on either side, so its paths are unknown."
            ))
        }
        let exhausted = oldSearch?.isExhausted == true || newSearch?.isExhausted == true
        if exhausted {
            diagnostics.append(FlowPathDiagnostic(
                code: .resourceLimit,
                message: Self.searchLimitMessage(function.displayName, budget: budget, old: oldSearch, new: newSearch)
            ))
        }
        if changes.count > limit {
            diagnostics.append(FlowPathDiagnostic(
                code: .resourceLimit,
                message: "\(function.displayName) lists the first \(limit) of \(changes.count) changed paths."
            ))
        }
        self.init(
            id: function.id,
            displayName: function.displayName,
            path: function.path,
            paths: changes.prefix(limit).compactMap(matcher.change(for:)),
            pathCounts: FlowPathCounts(old: oldGraph?.pathCount(), new: newGraph?.pathCount()),
            changeCounts: FlowPathChangeCounts(changes.map(\.kind)),
            truncated: exhausted || changes.count > limit,
            diagnostics: diagnostics,
            entityID: function.entityChange.entityID
        )
    }

    /// How many of the listed path changes have `kind`; `changeCounts` also counts those the limit left out.
    public func count(of kind: FlowPathChangeKind) -> Int {
        paths.count { $0.kind == kind }
    }

    /// What ran out when a search hit its step budget: all of it, or the new graph's half when the old graph
    /// finished within the rest.
    private static func searchLimitMessage(
        _ name: String,
        budget: Int,
        old: FlowPathSearch?,
        new: FlowPathSearch?
    ) -> String {
        let used = if let new, let old {
            old.isExhausted
                ? "used all \(budget) of its steps (\(new.steps) in the new graph, \(old.steps) in the old)"
                : "used all \(new.steps) steps the new graph may take, half of \(budget),"
        } else {
            "used all \(budget) of its steps"
        }
        return "The path search in \(name) \(used) before it finished, so some changed paths are missing, and a path "
            + "listed as added or removed may have a counterpart the search did not reach."
    }
}

/// A function delta's node and edge deltas by the graph node and edge IDs they hold.
///
/// Every graph node gets a *key*, a small integer that is the same for an old and a new node of one node delta: the
/// node delta's position in the function delta, or for a node no node delta holds, a key of its own after them.
struct FlowPathDeltaLookup {
    let nodes: [FlowNodeDelta]
    let oldNodes: [StableID: Int]
    let newNodes: [StableID: Int]
    let oldEdges: [StableID: FlowEdgeDelta]
    let newEdges: [StableID: FlowEdgeDelta]
    /// The first key for old nodes no node delta holds; new ones follow the old graph's nodes.
    let oldFallbackKey: Int
    let newFallbackKey: Int

    /// The first delta in delta order wins when two hold the same graph ID.
    init(_ function: FunctionFlowDelta) {
        nodes = function.nodes
        oldNodes = Self.byID(function.nodes.indices) { function.nodes[$0].old?.id }
        newNodes = Self.byID(function.nodes.indices) { function.nodes[$0].new?.id }
        oldEdges = Self.byID(function.edges) { $0.old?.id }
        newEdges = Self.byID(function.edges) { $0.new?.id }
        oldFallbackKey = function.nodes.count
        newFallbackKey = oldFallbackKey + (function.oldGraph?.nodes.count ?? 0)
    }

    private static func byID<Delta>(_ deltas: some Sequence<Delta>, key: (Delta) -> StableID?) -> [StableID: Delta] {
        var result: [StableID: Delta] = [:]
        for delta in deltas {
            guard let id = key(delta), result[id] == nil else { continue }
            result[id] = delta
        }
        return result
    }
}
