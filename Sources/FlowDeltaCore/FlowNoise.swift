/// Why a modified node's change may not change behavior. Higher levels need more reasoning to prove.
public enum FlowNoiseLevel: Int, Codable, CaseIterable, Comparable, Sendable {
    /// Only whitespace or comments changed.
    case formatting = 1
    /// Only optional syntax changed, such as a statement-ending semicolon or a `self.` receiver.
    case optionalSyntax = 2
    /// The statement was rewritten into an equivalent form, such as `a += b` for `a = a + b`. Never hidden.
    case rewrite = 3

    public static func < (lhs: FlowNoiseLevel, rhs: FlowNoiseLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var displayName: String {
        switch self {
        case .formatting: "formatting"
        case .optionalSyntax: "optional syntax"
        case .rewrite: "rewrite"
        }
    }
}

/// Which noise a review hides.
public enum FlowNoisePolicy: String, Codable, CaseIterable, Sendable {
    case showAll = "show-all"
    case hideFormatting = "hide-formatting"
    case hideCosmetic = "hide-cosmetic"

    public var displayName: String {
        switch self {
        case .showAll: "Show All Changes"
        case .hideFormatting: "Hide Formatting"
        case .hideCosmetic: "Hide Cosmetic Changes"
        }
    }

    /// Whether a node with `level` noise is shown as unchanged. Rewrites are always shown.
    public func hides(_ level: FlowNoiseLevel?) -> Bool {
        switch (self, level) {
        case (.hideFormatting, .formatting), (.hideCosmetic, .formatting), (.hideCosmetic, .optionalSyntax): true
        default: false
        }
    }
}

/// A function delta as a noise policy shows it.
public struct FlowNoiseFilterResult: Hashable, Sendable {
    public let function: FunctionFlowDelta
    /// The modified nodes the policy shows as retained.
    public let hiddenNodeIDs: Set<StableID>
}

public enum FlowNoiseFilter {
    /// Shows hidden modified nodes and edges that repeat their labels as retained. Prunes the causality those
    /// nodes triggered and shows an affected node left without causality as retained.
    public static func apply(_ policy: FlowNoisePolicy, to function: FunctionFlowDelta) -> FlowNoiseFilterResult {
        let hidden = hiddenNodeIDs(policy, in: function)
        guard !hidden.isEmpty else {
            return FlowNoiseFilterResult(function: function, hiddenNodeIDs: [])
        }
        let nodes = function.nodes.map { node -> FlowNodeDelta in
            if hidden.contains(node.id) {
                return node.with(state: .retained, causality: [])
            }
            let causality = node.causality.filter { !hidden.contains($0.triggerID) }
            let state: DeltaState = node.state == .affected && causality.isEmpty ? .retained : node.state
            return node.with(state: state, causality: causality)
        }
        let filtered = FunctionFlowDelta(
            id: function.id,
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph,
            nodes: nodes,
            edges: hidingEdgeLabels(in: function, ownedBy: hidden),
            dataFlow: function.dataFlow,
            classifications: function.classifications
        )
        return FlowNoiseFilterResult(function: filtered, hiddenNodeIDs: hidden)
    }

    private static func hidingEdgeLabels(
        in function: FunctionFlowDelta,
        ownedBy hidden: Set<StableID>
    ) -> [FlowEdgeDelta] {
        let oldNodes = Dictionary(function.nodes.compactMap { node in
            node.old.map { ($0.id, node) }
        }, uniquingKeysWith: { first, _ in first })
        return function.edges.map { change in
            guard change.state == .modified, let old = change.old, let new = change.new,
                  old.kind == new.kind, old.label != new.label,
                  let source = oldNodes[old.source], source.new?.id == new.source,
                  let target = oldNodes[old.target], target.new?.id == new.target,
                  [source, target].contains(where: { node in
                      hidden.contains(node.id) && old.label == node.old?.label && new.label == node.new?.label
                  })
            else { return change }
            return FlowEdgeDelta(id: change.id, old: old, new: new, state: .retained)
        }
    }

    /// The report with every function delta as `policy` shows it.
    public static func apply(_ policy: FlowNoisePolicy, to report: RevisionFlowDeltaReport) -> RevisionFlowDeltaReport {
        guard policy != .showAll else { return report }
        let files = report.files.map { file in
            FileFlowDelta(
                comparison: file.comparison,
                entityChanges: file.entityChanges,
                functionDeltas: file.functionDeltas.map { apply(policy, to: $0).function },
                diagnostics: file.diagnostics
            )
        }
        return RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns,
            concernTypeScopes: report.concernTypeScopes,
            concernScopeVersion: report.concernScopeVersion
        )
    }

    /// How many nodes `policy` hides across a report, for a "N hidden — Show" link.
    public static func hiddenNodeCount(_ policy: FlowNoisePolicy, in report: RevisionFlowDeltaReport) -> Int {
        report.functionDeltas.reduce(0) { count, function in
            count + hiddenNodeIDs(policy, in: function).count
        }
    }

    private static func hiddenNodeIDs(_ policy: FlowNoisePolicy, in function: FunctionFlowDelta) -> Set<StableID> {
        let candidates = Set(function.nodes.filter { $0.state == .modified && policy.hides($0.noise) }.map(\.id))
        guard !candidates.isEmpty else { return [] }
        return candidates.subtracting(reordering(in: function).nodes)
    }

    /// The statements outside the longest unchanged order in each rewired straight-line region.
    static func reordering(in function: FunctionFlowDelta) -> (nodes: Set<StableID>, edges: Set<StableID>) {
        let rewired = function.edges.filter {
            ($0.state == .added || $0.state == .removed) && ($0.new ?? $0.old)?.kind == .fallthrough
        }
        guard !rewired.isEmpty else { return ([], []) }
        let matched = function.nodes.compactMap { node -> (id: StableID, old: FlowNode, new: FlowNode)? in
            guard let old = node.old, let new = node.new,
                  !old.isStructural, !new.isStructural, !old.sourceRanges.isEmpty, !new.sourceRanges.isEmpty
            else { return nil }
            return (node.id, old, new)
        }
        let oldIDs = Dictionary(matched.map { ($0.old.id, $0.id) }, uniquingKeysWith: { first, _ in first })
        let newIDs = Dictionary(matched.map { ($0.new.id, $0.id) }, uniquingKeysWith: { first, _ in first })
        let regions = reorderRegions(edges: function.edges, rewired: rewired, oldIDs: oldIDs, newIDs: newIDs)
        let byID = Dictionary(uniqueKeysWithValues: matched.map { ($0.id, $0) })
        var reordered: Set<StableID> = []
        var edges: Set<StableID> = []
        let oldSynthetic = Set(function.nodes.compactMap { $0.old?.isStructural == true ? $0.old?.id : nil })
        let newSynthetic = Set(function.nodes.compactMap { $0.new?.isStructural == true ? $0.new?.id : nil })
        for region in regions where region.count > 1 {
            let paired = region.compactMap { byID[$0] }.sorted {
                ($0.old.sourceOrder, $0.id) < ($1.old.sourceOrder, $1.id)
            }
            let order = paired.map(\.new.sourceOrder)
            let anchors = longestIncreasingSubsequence(in: order)
            guard anchors.count < paired.count else { continue }
            reordered.formUnion(paired.indices.filter { !anchors.contains($0) }.map { paired[$0].id })
            for delta in rewired {
                guard let edge = delta.new ?? delta.old else { continue }
                let ids = delta.new == nil ? oldIDs : newIDs
                let synthetic = delta.new == nil ? oldSynthetic : newSynthetic
                let sourceInRegion = ids[edge.source].map(region.contains) == true
                let targetInRegion = ids[edge.target].map(region.contains) == true
                if (sourceInRegion && targetInRegion) || (sourceInRegion && synthetic.contains(edge.target))
                    || (targetInRegion && synthetic.contains(edge.source))
                {
                    edges.insert(delta.id)
                }
            }
        }
        return (reordered, edges)
    }

    /// Ties keep the earliest target order. The suffix lengths make reconstruction independent of node state.
    private static func longestIncreasingSubsequence(in order: [Int]) -> Set<Int> {
        var lengths = Array(repeating: 1, count: order.count)
        for index in order.indices.reversed() {
            for successor in (index + 1) ..< order.count where order[index] < order[successor] {
                lengths[index] = max(lengths[index], lengths[successor] + 1)
            }
        }
        let byTarget = order.indices.sorted { (order[$0], $0) < (order[$1], $1) }
        var remaining = lengths.max() ?? 0
        var lastIndex = -1
        var lastOrder = Int.min
        var anchors: Set<Int> = []
        for index in byTarget where index > lastIndex && order[index] > lastOrder && lengths[index] == remaining {
            anchors.insert(index)
            lastIndex = index
            lastOrder = order[index]
            remaining -= 1
        }
        return anchors
    }

    private static func reorderRegions(
        edges: [FlowEdgeDelta], rewired: [FlowEdgeDelta], oldIDs: [StableID: StableID], newIDs: [StableID: StableID]
    ) -> [Set<StableID>] {
        var seeds: Set<StableID> = []
        var neighbors: [StableID: [StableID]] = [:]
        func connect(_ source: StableID, _ target: StableID) {
            neighbors[source, default: []].append(target)
            neighbors[target, default: []].append(source)
        }
        for delta in rewired {
            guard let edge = delta.new ?? delta.old else { continue }
            let ids = delta.new == nil ? oldIDs : newIDs
            let endpoints = [edge.source, edge.target].compactMap { ids[$0] }
            seeds.formUnion(endpoints)
            if endpoints.count == 2 {
                connect(endpoints[0], endpoints[1])
            }
        }
        guard !seeds.isEmpty else { return [] }

        // A moved block can retain its internal edges. Follow only retained links that are linear in both graphs.
        let oldLinear = linearFallthroughs(in: edges.compactMap(\.old))
        let newLinear = linearFallthroughs(in: edges.compactMap(\.new))
        for delta in edges where delta.state == .retained {
            guard let old = delta.old, let new = delta.new,
                  oldLinear.contains(old.id), newLinear.contains(new.id),
                  let source = oldIDs[old.source], let target = oldIDs[old.target],
                  newIDs[new.source] == source, newIDs[new.target] == target
            else { continue }
            connect(source, target)
        }
        var regions: [Set<StableID>] = []
        var visited: Set<StableID> = []
        for seed in seeds where visited.insert(seed).inserted {
            var region: Set<StableID> = [seed]
            var pending = [seed]
            while let node = pending.popLast() {
                for neighbor in neighbors[node, default: []] where visited.insert(neighbor).inserted {
                    region.insert(neighbor)
                    pending.append(neighbor)
                }
            }
            regions.append(region)
        }
        return regions
    }

    private static func linearFallthroughs(in edges: [FlowEdge]) -> Set<StableID> {
        let outgoing = Dictionary(grouping: edges, by: \.source)
        let incoming = Dictionary(grouping: edges, by: \.target)
        return Set(edges.compactMap { edge in
            guard edge.kind == .fallthrough, outgoing[edge.source]?.count == 1, incoming[edge.target]?.count == 1
            else { return nil }
            return edge.id
        })
    }

    /// The highest noise level of a function's changed nodes, or nil when some change is real. A function whose
    /// changes are all noise at or below `.optionalSyntax` is cosmetic; all rewrites make it a refactoring.
    ///
    /// Every changed node must carry noise: a modified node any level, an added or removed node only `.rewrite`
    /// (the declaration an inlined or extracted local leaves behind). Every edge must be retained, or else
    /// - modified only in a label that repeats the label of a noisy modified endpoint, as a case edge repeats its
    ///   case's header;
    /// - added or removed with an endpoint that is an added or removed rewrite; or
    /// - added or removed between paired nodes that the other graph connects only through added or removed
    ///   rewrites, starting with an edge of the same kind and label: the edges that reroute around such a node.
    public static func noiseLevel(of function: FunctionFlowDelta) -> FlowNoiseLevel? {
        let changed = function.nodes.filter { $0.state == .added || $0.state == .removed || $0.state == .modified }
        guard !changed.isEmpty else { return nil }
        var highest: FlowNoiseLevel = .formatting
        for node in changed {
            guard let noise = node.noise, node.state == .modified || noise == .rewrite else { return nil }
            highest = max(highest, noise)
        }
        guard !function.edges.allSatisfy({ $0.state == .retained }) else { return highest }
        let tolerance = NoisyEdgeTolerance(function)
        return function.edges.allSatisfy { $0.state == .retained || tolerance.tolerates($0) } ? highest : nil
    }
}

/// Which changed edges of a function only follow its noisy nodes. See `FlowNoiseFilter.noiseLevel(of:)`.
private struct NoisyEdgeTolerance {
    /// One graph's nodes by their own IDs, its edges by source, and the state its rewrites have there.
    private struct Side {
        let rewriteState: DeltaState
        let nodes: [StableID: FlowNodeDelta]
        let outgoing: [StableID: [FlowEdge]]
        let node: (FlowNodeDelta) -> FlowNode?

        func isRewrite(_ id: StableID) -> Bool {
            let delta = nodes[id]
            return delta?.state == rewriteState && delta?.noise == .rewrite
        }
    }

    private let old: Side
    private let new: Side

    init(_ function: FunctionFlowDelta) {
        func index(_ node: (FlowNodeDelta) -> FlowNode?) -> [StableID: FlowNodeDelta] {
            var result: [StableID: FlowNodeDelta] = [:]
            for delta in function.nodes {
                if let id = node(delta)?.id, result[id] == nil {
                    result[id] = delta
                }
            }
            return result
        }
        old = Side(
            rewriteState: .removed,
            nodes: index(\.old),
            outgoing: Dictionary(grouping: function.oldGraph?.edges ?? [], by: \.source),
            node: \.old
        )
        new = Side(
            rewriteState: .added,
            nodes: index(\.new),
            outgoing: Dictionary(grouping: function.newGraph?.edges ?? [], by: \.source),
            node: \.new
        )
    }

    func tolerates(_ delta: FlowEdgeDelta) -> Bool {
        switch delta.state {
        case .retained, .affected:
            true
        case .modified:
            delta.old.flatMap { old in delta.new.map { echoesNoisyLabel(old: old, new: $0) } } ?? false
        case .added:
            delta.new.map { reroutes($0, on: new, other: old) } ?? false
        case .removed:
            delta.old.map { reroutes($0, on: old, other: new) } ?? false
        }
    }

    /// Whether a paired edge changed only its label, to the labels of a noisy modified endpoint.
    private func echoesNoisyLabel(old edge: FlowEdge, new peer: FlowEdge) -> Bool {
        [(edge.source, peer.source), (edge.target, peer.target)].contains { oldID, newID in
            guard let node = old.nodes[oldID], node.new?.id == newID, node.state == .modified, node.noise != nil
            else { return false }
            return edge.label == node.old?.label && peer.label == node.new?.label
        }
    }

    /// Whether `edge` touches a rewrite on its own side, or its endpoints' counterparts are connected in the other
    /// graph only through rewrites, starting with an edge of its kind and label.
    private func reroutes(_ edge: FlowEdge, on side: Side, other: Side) -> Bool {
        if side.isRewrite(edge.source) || side.isRewrite(edge.target) {
            return true
        }
        guard let start = side.nodes[edge.source].flatMap(other.node)?.id,
              let goal = side.nodes[edge.target].flatMap(other.node)?.id
        else { return false }
        var pending = other.outgoing[start, default: []]
            .filter { $0.kind == edge.kind && $0.label == edge.label && other.isRewrite($0.target) }
            .map(\.target)
        var visited = Set(pending)
        while let current = pending.popLast() {
            for next in other.outgoing[current, default: []] {
                if next.target == goal {
                    return true
                }
                if other.isRewrite(next.target), visited.insert(next.target).inserted {
                    pending.append(next.target)
                }
            }
        }
        return false
    }
}
