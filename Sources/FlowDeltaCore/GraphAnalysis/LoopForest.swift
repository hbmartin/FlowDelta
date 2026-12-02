/// A natural loop: a header and every node that can reach one of its back edges without passing the header.
public struct NaturalLoop: Hashable, Sendable {
    public let header: StableID
    /// The back edges into the header, sorted by ID.
    public let backEdgeIDs: [StableID]
    /// The loop's nodes, including the header, in graph order.
    public let body: [StableID]

    public init(header: StableID, backEdgeIDs: [StableID], body: [StableID]) {
        self.header = header
        self.backEdgeIDs = backEdgeIDs.sorted()
        self.body = body
    }
}

/// The loops of a graph, found from its dominator tree.
///
/// An edge `a → h` is a back edge when `h` dominates `a`, which includes a self-loop. The back edges into one header
/// make one natural loop. A retreating edge (one whose target a depth-first search from the entry reaches no later
/// than its source) that is not a back edge enters a cycle with more than one entry; it is reported in
/// `irreducibleEdgeIDs` and makes no loop. Edges from nodes the entry cannot reach are neither.
public struct LoopForest: Sendable {
    public let backEdgeIDs: Set<StableID>
    /// The loops, ordered by header in graph order. Two loops are either nested or disjoint.
    public let loops: [NaturalLoop]
    public let irreducibleEdgeIDs: Set<StableID>

    private let positions: [StableID: Int]
    /// Each node's innermost loop, as a position in `loops`, or -1.
    private let innermost: [Int]
    /// Whether each index edge is a back edge or an irreducible edge.
    let isRetreating: [Bool]
    /// Each loop's body as index positions, in graph order.
    let bodyPositions: [[Int]]
    /// The loop each node heads, as a position in `loops`, or -1.
    let loopByHeader: [Int]

    public init(_ index: FlowGraphIndex, dominators: DominatorTree) {
        positions = index.positions
        let count = index.nodeCount
        var rank = [Int](repeating: -1, count: count)
        if let entry = index.position(of: dominators.rootID) {
            let order = GraphTraversal.reversePostorder(from: [entry], successors: index.successorPositions)
            for (position, node) in order.enumerated() {
                rank[node] = position
            }
        }
        var retreating = [Bool](repeating: false, count: index.edges.count)
        var latchesByHeader = [[Int]](repeating: [], count: count)
        var backEdges: Set<StableID> = []
        var irreducible: Set<StableID> = []
        for edge in index.edges.indices {
            let source = index.edgeSources[edge]
            let target = index.edgeTargets[edge]
            guard rank[source] >= 0, rank[target] >= 0, rank[target] <= rank[source] else { continue }
            retreating[edge] = true
            if dominators.dominates(position: target, position: source) {
                latchesByHeader[target].append(edge)
                backEdges.insert(index.edges[edge].id)
            } else {
                irreducible.insert(index.edges[edge].id)
            }
        }
        var loops: [NaturalLoop] = []
        var bodies: [[Int]] = []
        var loopByHeader = [Int](repeating: -1, count: count)
        for header in 0 ..< count where !latchesByHeader[header].isEmpty {
            let body = Self.body(header: header, latches: latchesByHeader[header], index: index, rank: rank)
            loopByHeader[header] = loops.count
            bodies.append(body)
            loops.append(NaturalLoop(
                header: index.nodeIDs[header],
                backEdgeIDs: latchesByHeader[header].map { index.edges[$0].id },
                body: body.map { index.nodeIDs[$0] }
            ))
        }
        var innermost = [Int](repeating: -1, count: count)
        // Larger loops first, so each node ends with the smallest loop that contains it.
        for loop in bodies.indices.sorted(by: { (bodies[$1].count, $0) < (bodies[$0].count, $1) }) {
            for node in bodies[loop] {
                innermost[node] = loop
            }
        }
        backEdgeIDs = backEdges
        irreducibleEdgeIDs = irreducible
        self.loops = loops
        self.innermost = innermost
        isRetreating = retreating
        bodyPositions = bodies
        self.loopByHeader = loopByHeader
    }

    /// The smallest loop whose body contains `id`.
    public func innermostLoop(containing id: StableID) -> NaturalLoop? {
        guard let position = positions[id], innermost[position] >= 0 else { return nil }
        return loops[innermost[position]]
    }

    /// The header and every reachable node that reaches a latch without passing the header, in graph order.
    private static func body(header: Int, latches: [Int], index: FlowGraphIndex, rank: [Int]) -> [Int] {
        var inBody = [Bool](repeating: false, count: index.nodeCount)
        inBody[header] = true
        var pending: [Int] = []
        for latch in latches.map({ index.edgeSources[$0] }) where !inBody[latch] {
            inBody[latch] = true
            pending.append(latch)
        }
        while let current = pending.popLast() {
            for predecessor in index.predecessorPositions[current]
                where rank[predecessor] >= 0 && !inBody[predecessor]
            {
                inBody[predecessor] = true
                pending.append(predecessor)
            }
        }
        return inBody.indices.filter { inBody[$0] }
    }
}
