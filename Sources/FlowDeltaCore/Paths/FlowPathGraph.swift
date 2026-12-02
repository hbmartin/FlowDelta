/// One graph of a function delta, prepared for counting and searching its paths.
///
/// Back edges and irreducible edges are cut as Ball–Larus cut them: a path that takes one ends there, and the edge's
/// target starts paths of its own. What is left is acyclic, so paths are finite and counted over
/// `FlowGraphAnalysis.acyclicTopologicalOrder`. Node and edge facts are kept by index position.
struct FlowPathGraph {
    enum Side {
        case old
        case new
    }

    let index: FlowGraphIndex
    /// Each node's key, the same for both nodes of one node delta (see `FlowPathDeltaLookup`).
    let keys: [Int]
    /// Each node's `FlowNodeDelta` ID, or its own ID when the delta has no node for it.
    let deltaIDs: [StableID]
    let labels: [String]
    /// Each node's delta state, `retained` when the delta has no node for it.
    let states: [DeltaState]
    /// Whether each node holds no statement: an entry, an exit or a synthesized node.
    let structural: [Bool]
    /// Whether each node's delta is added, removed or modified.
    let changedNodes: [Bool]
    /// Whether each edge's delta is added, removed or modified.
    let changedEdges: [Bool]
    /// What makes each edge the same branch as an edge of the other graph: the edge delta that pairs them, or else
    /// the edge's kind and label.
    let branchKeys: [String]
    /// Whether each edge is a back edge or an irreducible edge.
    let retreating: [Bool]
    /// Whether taking each edge is a decision: its source has another way out that is not an implicit throw, or the
    /// edge is an implicit throw.
    let recordsBranch: [Bool]
    /// Each node's outgoing edges, by target source order and then edge ID.
    let orderedOutgoing: [[Int]]
    /// The reachable nodes in topological order of the cut graph, then the unreachable ones.
    let topologicalOrder: [Int]
    /// Where paths start: the entry, then the targets of cut edges in topological order.
    let segmentStarts: [Int]
    /// Whether a change lies on some path from each node: the node, an edge leaving it, or a node after it changed.
    let reachesChange: [Bool]

    init(_ graph: ControlFlowGraph, side: Side, lookup: FlowPathDeltaLookup) {
        let analysis = FlowGraphAnalysis(graph)
        let index = analysis.index
        self.index = index
        let nodeKeys = side == .old ? lookup.oldNodes : lookup.newNodes
        let fallback = side == .old ? lookup.oldFallbackKey : lookup.newFallbackKey
        let deltaPositions = index.nodeIDs.map { nodeKeys[$0] }
        keys = deltaPositions.indices.map { deltaPositions[$0] ?? fallback + $0 }
        deltaIDs = index.nodeIDs.indices.map { position in
            deltaPositions[position].map { lookup.nodes[$0].id } ?? index.nodeIDs[position]
        }
        labels = index.nodes.map(\.label)
        states = deltaPositions.map { $0.map { lookup.nodes[$0].state } ?? .retained }
        structural = index.nodes.map(\.isStructural)
        changedNodes = states.map(Self.isChange)
        let edgeDeltas = side == .old ? lookup.oldEdges : lookup.newEdges
        let edgeDeltaList = index.edges.map { edgeDeltas[$0.id] }
        changedEdges = edgeDeltaList.map { $0.map { Self.isChange($0.state) } ?? false }
        branchKeys = index.edges.indices.map { position in
            if let delta = edgeDeltaList[position], delta.old != nil, delta.new != nil {
                return "delta:" + delta.id.rawValue
            }
            let edge = index.edges[position]
            return "kind:\(edge.kind.rawValue):" + (edge.label.map { "=" + $0 } ?? "")
        }
        retreating = analysis.loops.isRetreating
        recordsBranch = Self.decisionEdges(index, implicit: analysis.implicitExceptionEdgeIDs)
        orderedOutgoing = index.outgoingEdges.map { edges in
            edges.sorted { lhs, rhs in
                let left = index.nodes[index.edgeTargets[lhs]].sourceOrder
                let right = index.nodes[index.edgeTargets[rhs]].sourceOrder
                return left == right ? index.edges[lhs].id < index.edges[rhs].id : left < right
            }
        }
        let order = analysis.acyclicTopologicalOrder.compactMap(index.position(of:))
        topologicalOrder = order
        segmentStarts = Self.segmentStarts(index, order: order, retreating: analysis.loops.isRetreating)
        reachesChange = Self.reachesChange(
            index,
            order: order,
            retreating: analysis.loops.isRetreating,
            changes: (changedNodes, changedEdges)
        )
    }

    /// Whether a delta state counts as a change for paths. Affected nodes do not.
    static func isChange(_ state: DeltaState) -> Bool {
        state == .added || state == .removed || state == .modified
    }

    /// How many paths the graph has, saturating at `Int.max`.
    func pathCount() -> Int {
        var counts = [Int](repeating: 0, count: index.nodeCount)
        for node in topologicalOrder.reversed() {
            let edges = index.outgoingEdges[node]
            guard !edges.isEmpty else {
                counts[node] = 1
                continue
            }
            var total = 0
            for edge in edges {
                total = Self.saturatingSum(total, retreating[edge] ? 1 : counts[index.edgeTargets[edge]])
            }
            counts[node] = total
        }
        return segmentStarts.reduce(0) { Self.saturatingSum($0, counts[$1]) }
    }

    static func saturatingSum(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }

    private static func decisionEdges(_ index: FlowGraphIndex, implicit: Set<StableID>) -> [Bool] {
        let isImplicit = index.edges.map { implicit.contains($0.id) }
        var records = [Bool](repeating: false, count: index.edges.count)
        for edges in index.outgoingEdges where edges.count > 1 {
            let explicitCount = edges.count { !isImplicit[$0] }
            for edge in edges {
                records[edge] = isImplicit[edge] || explicitCount > 1
            }
        }
        return records
    }

    private static func segmentStarts(_ index: FlowGraphIndex, order: [Int], retreating: [Bool]) -> [Int] {
        var isStart = [Bool](repeating: false, count: index.nodeCount)
        for edge in index.edges.indices where retreating[edge] {
            isStart[index.edgeTargets[edge]] = true
        }
        let entry = index.position(of: index.entryID)
        let headers = order.filter { isStart[$0] && $0 != entry }
        return (entry.map { [$0] } ?? []) + headers
    }

    private static func reachesChange(
        _ index: FlowGraphIndex,
        order: [Int],
        retreating: [Bool],
        changes: (nodes: [Bool], edges: [Bool])
    ) -> [Bool] {
        var reaches = changes.nodes
        for node in order.reversed() where !reaches[node] {
            let reachesLater = index.outgoingEdges[node].contains { edge in
                changes.edges[edge] || (!retreating[edge] && reaches[index.edgeTargets[edge]])
            }
            reaches[node] = reachesLater
        }
        return reaches
    }
}
