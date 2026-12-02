/// How control enters and leaves a set of nodes.
public struct FlowRegionShape: Hashable, Sendable {
    /// Whether the entry is in the set and every edge into the set from outside it targets the entry.
    public let isSingleEntry: Bool
    /// Where control goes when the set completes normally, or nil when no edge leaves it that way.
    public let continuationID: StableID?
    /// The edges that leave the set for somewhere other than the continuation, sorted by ID.
    public let earlyExitEdgeIDs: [StableID]

    public init(isSingleEntry: Bool, continuationID: StableID?, earlyExitEdgeIDs: [StableID]) {
        self.isSingleEntry = isSingleEntry
        self.continuationID = continuationID
        self.earlyExitEdgeIDs = earlyExitEdgeIDs.sorted()
    }
}

/// Single-entry regions of a control-flow graph.
public enum FlowRegionAnalysis {
    /// Edges that leave the statement they are in instead of completing it.
    static let jumpKinds: Set<FlowEdgeKind> = [.returnFlow, .throwFlow, .breakFlow, .continueFlow]
    /// Edges that choose between successors.
    static let decisionKinds: Set<FlowEdgeKind> = [.conditionTrue, .conditionFalse, .switchCase, .catchFlow]

    /// How control enters and leaves `nodeIDs` through the index's edges.
    ///
    /// The continuation is the target outside the set that most edges of normal completion lead to: every kind except
    /// return, throw, break and continue. When no such edge leaves the set, it is the target most `break` edges lead
    /// to, as when every case of a `switch` ends in a break. Ties go to the earliest target in graph order. Every
    /// other edge out of the set is an early exit, including a `try` statement's throw edge when the index keeps it.
    /// IDs the index does not know are ignored.
    public static func shape(of nodeIDs: Set<StableID>, entry: StableID, in index: FlowGraphIndex) -> FlowRegionShape {
        var members = [Bool](repeating: false, count: index.nodeCount)
        for id in nodeIDs {
            if let position = index.position(of: id) {
                members[position] = true
            }
        }
        return shape(members: members, entry: index.position(of: entry), in: index)
    }

    /// Regions recovered from the graph alone, for reports made before builders recorded regions.
    ///
    /// Each loop header (from the natural loops of `dominators`) and each node with a decision edge and two or more
    /// distinct successors starts a candidate region.
    ///
    /// **Continuation.** The first node outside the header's loop on the start node's chain of post-dominators over
    /// paths that complete normally. Those paths leave out jumps (return, throw and continue edges, and break edges
    /// that leave their innermost loop) and end at the function's normal end: the exit when a reachable node falls
    /// through to it, otherwise the last reachable node in graph order that is entered without a jump and cannot be
    /// left without one, such as the final `return`. So an early `return` inside a branch is an early exit while the
    /// final one still completes, and the breaks that end a `switch` case complete it. When the start cannot
    /// complete that way, `postDominators`, built over the same graph, is used if it gives a node other than the
    /// sink, the exit or the error exit.
    ///
    /// **Nodes.** Every node the start reaches without a return, throw, break or continue edge and without passing
    /// the continuation, the entry, the exit or the error exit; for a loop, also its natural body. A node entered
    /// only by jumps from the region, such as a `catch` handler, joins it when everything it reaches without a jump
    /// stays single-entry. Candidates with fewer than two nodes or with another entry are dropped. A graph cannot tell
    /// `else if` from a following `if`, and when one branch of a decision never completes normally the region ends
    /// where the other branch starts.
    ///
    /// Regions are `.loop` for loop headers, then `.switch` or `.try` for nodes with case or catch edges, `.guard`
    /// for conditions labeled `guard …`, `.if` for other conditions and `.other` otherwise. Each region's ID derives
    /// from its entry, its owner is the entry's first syntax ID (or the entry when it has none), its parent is the
    /// smallest other region that contains all its nodes, and the result is sorted by ID. The search is linear in
    /// the graph for each candidate, so it is meant for function-sized graphs.
    public static func hammocks(
        _ index: FlowGraphIndex,
        dominators: DominatorTree,
        postDominators: DominatorTree
    ) -> [FlowRegion] {
        HammockSearch(index, dominators: dominators, postDominators: postDominators).regions()
    }

    // MARK: Shape

    static func shape(members: [Bool], entry: Int?, in index: FlowGraphIndex) -> FlowRegionShape {
        var isSingleEntry = entry.map { members[$0] } ?? false
        var exits: [Int] = []
        for node in members.indices where members[node] {
            if node != entry, index.incomingEdges[node].contains(where: { !members[index.edgeSources[$0]] }) {
                isSingleEntry = false
            }
            exits += index.outgoingEdges[node].filter { !members[index.edgeTargets[$0]] }
        }
        let continuation = mostCommonTarget(of: exits.filter { !jumpKinds.contains(index.edges[$0].kind) }, in: index)
            ?? mostCommonTarget(of: exits.filter { index.edges[$0].kind == .breakFlow }, in: index)
        return FlowRegionShape(
            isSingleEntry: isSingleEntry,
            continuationID: continuation.map { index.nodeIDs[$0] },
            earlyExitEdgeIDs: exits.filter { index.edgeTargets[$0] != continuation }.map { index.edges[$0].id }
        )
    }

    /// The target most of `edges` lead to, the earliest in graph order on a tie.
    private static func mostCommonTarget(of edges: [Int], in index: FlowGraphIndex) -> Int? {
        var counts: [Int: Int] = [:]
        for edge in edges {
            counts[index.edgeTargets[edge], default: 0] += 1
        }
        return counts.min { ($1.value, $0.key) < ($0.value, $1.key) }?.key
    }
}
