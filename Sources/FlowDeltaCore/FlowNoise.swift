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
    /// Shows hidden modified nodes as retained, prunes the causality they triggered, and shows an affected node
    /// left without causality as retained.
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
            edges: function.edges,
            dataFlow: function.dataFlow,
            classifications: function.classifications
        )
        return FlowNoiseFilterResult(function: filtered, hiddenNodeIDs: hidden)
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
            concerns: report.concerns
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
        return candidates.subtracting(reorderedNodeIDs(in: function))
    }

    /// Statements involved in changed fallthroughs whose relative order among matched statements reversed.
    static func reorderedNodeIDs(in function: FunctionFlowDelta) -> Set<StableID> {
        let rewired = function.edges.filter {
            ($0.state == .added || $0.state == .removed) && ($0.new ?? $0.old)?.kind == .fallthrough
        }
        guard !rewired.isEmpty else { return [] }
        let matched = function.nodes.compactMap { node -> (id: StableID, old: FlowNode, new: FlowNode)? in
            guard let old = node.old, let new = node.new,
                  !old.isSynthetic, !new.isSynthetic, !old.sourceRanges.isEmpty, !new.sourceRanges.isEmpty
            else { return nil }
            return (node.id, old, new)
        }
        let oldIDs = Dictionary(matched.map { ($0.old.id, $0.id) }, uniquingKeysWith: { first, _ in first })
        let newIDs = Dictionary(matched.map { ($0.new.id, $0.id) }, uniquingKeysWith: { first, _ in first })
        let candidates = reorderCandidates(edges: function.edges, rewired: rewired, oldIDs: oldIDs, newIDs: newIDs)
        let paired = matched.filter { candidates.contains($0.id) }.sorted {
            ($0.old.sourceOrder, $0.id) < ($1.old.sourceOrder, $1.id)
        }

        // An inversion has a higher target order before it or a lower target order after it in base order.
        var reordered: Set<StableID> = []
        var highest = Int.min
        for node in paired {
            if node.new.sourceOrder < highest {
                reordered.insert(node.id)
            }
            highest = max(highest, node.new.sourceOrder)
        }
        var lowest = Int.max
        for node in paired.reversed() {
            if node.new.sourceOrder > lowest {
                reordered.insert(node.id)
            }
            lowest = min(lowest, node.new.sourceOrder)
        }
        return reordered
    }

    private static func reorderCandidates(
        edges: [FlowEdgeDelta], rewired: [FlowEdgeDelta], oldIDs: [StableID: StableID], newIDs: [StableID: StableID]
    ) -> Set<StableID> {
        var candidates = Set(rewired.flatMap { delta -> [StableID] in
            guard let edge = delta.new ?? delta.old else { return [] }
            let ids = delta.new == nil ? oldIDs : newIDs
            return [edge.source, edge.target].compactMap { ids[$0] }
        })
        guard !candidates.isEmpty else { return [] }

        // A moved block can retain its internal edges. Follow only retained links that are linear in both graphs.
        let oldLinear = linearFallthroughs(in: edges.compactMap(\.old))
        let newLinear = linearFallthroughs(in: edges.compactMap(\.new))
        var neighbors: [StableID: [StableID]] = [:]
        for delta in edges where delta.state == .retained {
            guard let old = delta.old, let new = delta.new,
                  oldLinear.contains(old.id), newLinear.contains(new.id),
                  let source = oldIDs[old.source], let target = oldIDs[old.target],
                  newIDs[new.source] == source, newIDs[new.target] == target
            else { continue }
            neighbors[source, default: []].append(target)
            neighbors[target, default: []].append(source)
        }
        var pending = Array(candidates)
        while let node = pending.popLast() {
            for neighbor in neighbors[node, default: []] where candidates.insert(neighbor).inserted {
                pending.append(neighbor)
            }
        }
        return candidates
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
    public static func noiseLevel(of function: FunctionFlowDelta) -> FlowNoiseLevel? {
        guard function.edges.allSatisfy({ $0.state == .retained }) else { return nil }
        let changed = function.nodes.filter { $0.state == .added || $0.state == .removed || $0.state == .modified }
        guard !changed.isEmpty else { return nil }
        var highest: FlowNoiseLevel = .formatting
        for node in changed {
            guard node.state == .modified, let noise = node.noise else { return nil }
            highest = max(highest, noise)
        }
        return highest
    }
}
