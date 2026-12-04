/// One graph of a function delta, prepared for counting and searching its paths.
///
/// Back edges and irreducible edges are cut as Ball–Larus cut them: a path that takes one ends there, and the edge's
/// target starts paths of its own. What is left is acyclic, so paths are finite and counted over a topological order.
/// The graph needs dominators and loops for that, but not post-dominators or control dependence, so it builds them
/// itself rather than through `FlowGraphAnalysis`. Node and edge facts are kept by index position.
struct FlowPathGraph {
    enum Side {
        case old
        case new
    }

    let index: FlowGraphIndex
    /// Whether each edge is a back edge or an irreducible edge.
    let retreating: [Bool]
    /// The reachable nodes in topological order of the cut graph, earliest graph position first among ready nodes.
    let topologicalOrder: [Int]
    /// Where paths start: the entry, then the targets of cut edges in topological order.
    let segmentStarts: [Int]
    /// Whether each node's delta is added, removed or modified.
    let changedNodes: [Bool]
    /// Whether each edge's delta is added, removed or modified.
    let changedEdges: [Bool]
    /// Whether a change lies on some path from each node: the node, an edge leaving it, or a node after it changed.
    let reachesChange: [Bool]
    /// Whether a change lies on some path from a segment start. Without one the search finds no paths, so the facts
    /// below, which only the search and its paths read, are left empty.
    let hasChange: Bool

    /// Each node's key, the same for both nodes of one node delta (see `FlowPathDeltaLookup`).
    let keys: [Int]
    /// Each node's `FlowNodeDelta` ID, or its own ID when the delta has no node for it.
    let deltaIDs: [StableID]
    /// Each edge's delta ID, or the graph edge's ID when the delta has no edge for it.
    let edgeDeltaIDs: [StableID]
    let labels: [String]
    /// Each node's delta state, `retained` when the delta has no node for it.
    let states: [DeltaState]
    /// Whether each node holds no statement: an entry, an exit or a synthesized node.
    let structural: [Bool]
    /// What makes each edge the same branch as an edge of the other graph: the edge delta that pairs them, or else
    /// the edge's kind and label. Sibling edges that would share a kind and label add their target's delta ID, then
    /// their place among the siblings to that target.
    let branchKeys: [String]
    /// Whether taking each edge is a decision: its source has another way out that is not an implicit throw, or the
    /// edge is an implicit throw.
    let recordsBranch: [Bool]
    /// Whether each node decides where paths go apart from throwing: it has more than one way out that is not an
    /// implicit throw, so every edge leaving it records its branch.
    let decides: [Bool]
    /// Each node's outgoing edges, by target source order and then edge ID.
    let orderedOutgoing: [[Int]]

    init(_ graph: ControlFlowGraph, side: Side, lookup: FlowPathDeltaLookup) {
        let index = FlowGraphIndex(graph)
        self.index = index
        let dominators = DominatorTree(index, entryID: graph.entryID, exitIDs: [], direction: .dominators)
        let retreating = LoopForest(index, dominators: dominators).isRetreating
        self.retreating = retreating
        let reachable = (0 ..< index.nodeCount).map { dominators.isReachable(position: $0) }
        let order = Self.topologicalOrder(index, reachable: reachable, retreating: retreating)
        topologicalOrder = order
        segmentStarts = Self.segmentStarts(index, order: order, retreating: retreating)

        let nodeKeys = side == .old ? lookup.oldNodes : lookup.newNodes
        let deltaPositions = index.nodeIDs.map { nodeKeys[$0] }
        let states = deltaPositions.map { $0.map { lookup.nodes[$0].state } ?? .retained }
        changedNodes = states.map(Self.isChange)
        let edgeDeltas = side == .old ? lookup.oldEdges : lookup.newEdges
        let edgeDeltaList = index.edges.map { edgeDeltas[$0.id] }
        changedEdges = edgeDeltaList.map { $0.map { Self.isChange($0.state) } ?? false }
        let reachesChange = Self.reachesChange(
            index,
            order: order,
            retreating: retreating,
            changes: (changedNodes, changedEdges)
        )
        self.reachesChange = reachesChange
        hasChange = segmentStarts.contains { reachesChange[$0] }
        guard hasChange else {
            keys = []
            deltaIDs = []
            edgeDeltaIDs = []
            labels = []
            self.states = []
            structural = []
            branchKeys = []
            recordsBranch = []
            decides = []
            orderedOutgoing = []
            return
        }

        let fallback = side == .old ? lookup.oldFallbackKey : lookup.newFallbackKey
        keys = deltaPositions.indices.map { deltaPositions[$0] ?? fallback + $0 }
        let deltaIDs = index.nodeIDs.indices.map { position in
            deltaPositions[position].map { lookup.nodes[$0].id } ?? index.nodeIDs[position]
        }
        self.deltaIDs = deltaIDs
        edgeDeltaIDs = index.edges.indices.map { edgeDeltaList[$0]?.id ?? index.edges[$0].id }
        labels = index.nodes.map(\.label)
        self.states = states
        structural = index.nodes.map(\.isStructural)
        let orderedOutgoing = index.outgoingEdges.map { edges in
            edges.sorted { lhs, rhs in
                let left = index.nodes[index.edgeTargets[lhs]].sourceOrder
                let right = index.nodes[index.edgeTargets[rhs]].sourceOrder
                return left == right ? index.edges[lhs].id < index.edges[rhs].id : left < right
            }
        }
        self.orderedOutgoing = orderedOutgoing
        (recordsBranch, decides) = Self.decisions(index)
        branchKeys = Self.branchKeys(index, deltas: edgeDeltaList, deltaIDs: deltaIDs, ordered: orderedOutgoing)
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

    // MARK: Preparing

    /// Kahn's algorithm over the edges between reachable nodes that are not cut, taking the earliest graph position
    /// among ready nodes, as `FlowGraphAnalysis.acyclicTopologicalOrder` orders the reachable nodes.
    private static func topologicalOrder(_ index: FlowGraphIndex, reachable: [Bool], retreating: [Bool]) -> [Int] {
        let isForward = index.edges.indices.map { reachable[index.edgeSources[$0]] && !retreating[$0] }
        var waiting = [Int](repeating: 0, count: index.nodeCount)
        for edge in index.edges.indices where isForward[edge] {
            waiting[index.edgeTargets[edge]] += 1
        }
        var ready = PositionHeap()
        for node in 0 ..< index.nodeCount where reachable[node] && waiting[node] == 0 {
            ready.push(node)
        }
        var order: [Int] = []
        while let node = ready.pop() {
            order.append(node)
            for edge in index.outgoingEdges[node] where isForward[edge] {
                let target = index.edgeTargets[edge]
                waiting[target] -= 1
                if waiting[target] == 0 {
                    ready.push(target)
                }
            }
        }
        return order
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

    /// Which edges record their branch, and which nodes decide apart from throwing.
    private static func decisions(_ index: FlowGraphIndex) -> (edges: [Bool], nodes: [Bool]) {
        let isImplicit = FlowGraphAnalysis.implicitExceptionEdges(in: index)
        var records = [Bool](repeating: false, count: index.edges.count)
        var decides = [Bool](repeating: false, count: index.nodeCount)
        for (node, edges) in index.outgoingEdges.enumerated() where edges.count > 1 {
            let explicitCount = edges.count { !isImplicit[$0] }
            decides[node] = explicitCount > 1
            for edge in edges {
                records[edge] = isImplicit[edge] || explicitCount > 1
            }
        }
        return (records, decides)
    }

    private static func branchKeys(
        _ index: FlowGraphIndex,
        deltas: [FlowEdgeDelta?],
        deltaIDs: [StableID],
        ordered: [[Int]]
    ) -> [String] {
        var keys = index.edges.indices.map { position in
            if let delta = deltas[position], delta.old != nil, delta.new != nil {
                return "delta:" + delta.id.rawValue
            }
            let edge = index.edges[position]
            return "kind:\(edge.kind.rawValue):" + (edge.label.map { "=" + $0 } ?? "")
        }
        for siblings in ordered where siblings.count > 1 {
            var uses: [String: Int] = [:]
            for edge in siblings {
                uses[keys[edge], default: 0] += 1
            }
            let tied = siblings.filter { uses[keys[$0], default: 0] > 1 }
            var seen: [String: Int] = [:]
            for edge in tied {
                let key = keys[edge] + "→" + deltaIDs[index.edgeTargets[edge]].rawValue
                let place = seen[key, default: 0]
                seen[key] = place + 1
                keys[edge] = place == 0 ? key : key + "#\(place)"
            }
        }
        return keys
    }
}
