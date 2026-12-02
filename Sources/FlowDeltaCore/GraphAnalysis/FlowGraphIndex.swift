/// An adjacency index over a control-flow graph: its nodes and the edges a filter keeps.
///
/// Nodes keep the graph's order (source order, then ID); a repeated node ID keeps its first node. Edges keep the
/// graph's order (source, target, kind), and an edge whose source or target is not a node of the graph is left out.
/// Queries about an unknown node return empty results.
public struct FlowGraphIndex: Sendable {
    /// The graph's nodes in graph order.
    public let nodes: [FlowNode]
    /// The graph's node IDs in graph order.
    public let nodeIDs: [StableID]
    /// The kept edges in graph order.
    public let edges: [FlowEdge]
    public let entryID: StableID
    public let exitID: StableID
    public let errorExitID: StableID

    let positions: [StableID: Int]
    let edgeSources: [Int]
    let edgeTargets: [Int]
    /// Each node's kept outgoing edges, as positions in `edges`.
    let outgoingEdges: [[Int]]
    /// Each node's kept incoming edges, as positions in `edges`.
    let incomingEdges: [[Int]]
    /// Each node's distinct successors in edge order.
    let successorPositions: [[Int]]
    /// Each node's distinct predecessors in edge order.
    let predecessorPositions: [[Int]]

    /// Indexes `graph`, keeping the edges `includeEdge` accepts: by default every control edge.
    public init(
        _ graph: ControlFlowGraph,
        includeEdge: @escaping @Sendable (FlowEdge) -> Bool = { $0.kind != .dataDependency }
    ) {
        self.init(
            nodes: graph.nodes,
            edges: graph.edges.filter(includeEdge),
            entryID: graph.entryID,
            exitID: graph.exitID,
            errorExitID: graph.errorExitID
        )
    }

    init(nodes: [FlowNode], edges: [FlowEdge], entryID: StableID, exitID: StableID, errorExitID: StableID) {
        var positions: [StableID: Int] = [:]
        var unique: [FlowNode] = []
        unique.reserveCapacity(nodes.count)
        for node in nodes where positions[node.id] == nil {
            positions[node.id] = unique.count
            unique.append(node)
        }
        var kept: [FlowEdge] = []
        var sources: [Int] = []
        var targets: [Int] = []
        for edge in edges {
            guard let source = positions[edge.source], let target = positions[edge.target] else { continue }
            kept.append(edge)
            sources.append(source)
            targets.append(target)
        }
        self.init(
            nodes: unique,
            positions: positions,
            edges: kept,
            sources: sources,
            targets: targets,
            ends: (entryID, exitID, errorExitID)
        )
    }

    private init(
        nodes: [FlowNode],
        positions: [StableID: Int],
        edges: [FlowEdge],
        sources: [Int],
        targets: [Int],
        ends: (entry: StableID, exit: StableID, errorExit: StableID)
    ) {
        var outgoing = [[Int]](repeating: [], count: nodes.count)
        var incoming = [[Int]](repeating: [], count: nodes.count)
        for edge in edges.indices {
            outgoing[sources[edge]].append(edge)
            incoming[targets[edge]].append(edge)
        }
        self.nodes = nodes
        nodeIDs = nodes.map(\.id)
        self.edges = edges
        entryID = ends.entry
        exitID = ends.exit
        errorExitID = ends.errorExit
        self.positions = positions
        edgeSources = sources
        edgeTargets = targets
        outgoingEdges = outgoing
        incomingEdges = incoming
        successorPositions = Self.distinctEndpoints(outgoing, endpoints: targets)
        predecessorPositions = Self.distinctEndpoints(incoming, endpoints: sources)
    }

    /// The same nodes with only the edges whose positions `isIncluded` accepts, without re-hashing any ID.
    func keepingEdges(where isIncluded: (Int) -> Bool) -> FlowGraphIndex {
        let kept = edges.indices.filter(isIncluded)
        return FlowGraphIndex(
            nodes: nodes,
            positions: positions,
            edges: kept.map { edges[$0] },
            sources: kept.map { edgeSources[$0] },
            targets: kept.map { edgeTargets[$0] },
            ends: (entryID, exitID, errorExitID)
        )
    }

    var nodeCount: Int {
        nodes.count
    }

    func position(of id: StableID) -> Int? {
        positions[id]
    }

    public func contains(_ id: StableID) -> Bool {
        positions[id] != nil
    }

    public func node(id: StableID) -> FlowNode? {
        positions[id].map { nodes[$0] }
    }

    /// The distinct nodes `id` has an edge to, in edge order.
    public func successors(of id: StableID) -> [StableID] {
        guard let position = positions[id] else { return [] }
        return successorPositions[position].map { nodeIDs[$0] }
    }

    /// The distinct nodes with an edge to `id`, in edge order.
    public func predecessors(of id: StableID) -> [StableID] {
        guard let position = positions[id] else { return [] }
        return predecessorPositions[position].map { nodeIDs[$0] }
    }

    /// The kept edges leaving `id`, in graph edge order.
    public func outgoing(from id: StableID) -> [FlowEdge] {
        guard let position = positions[id] else { return [] }
        return outgoingEdges[position].map { edges[$0] }
    }

    /// The kept edges entering `id`, in graph edge order.
    public func incoming(to id: StableID) -> [FlowEdge] {
        guard let position = positions[id] else { return [] }
        return incomingEdges[position].map { edges[$0] }
    }

    /// The nodes reachable from `id` in reverse postorder of a depth-first search that visits successors in edge
    /// order. Every edge that does not close a cycle goes forward in this order.
    public func reversePostorder(from id: StableID) -> [StableID] {
        guard let position = positions[id] else { return [] }
        return GraphTraversal.reversePostorder(from: [position], successors: successorPositions).map { nodeIDs[$0] }
    }

    /// The nodes reachable from `id`, including `id` itself.
    public func reachable(from id: StableID) -> Set<StableID> {
        guard let position = positions[id] else { return [] }
        let visited = GraphTraversal.reach(from: [position], successors: successorPositions)
        return Set(nodeIDs.indices.filter { visited[$0] }.map { nodeIDs[$0] })
    }

    private static func distinctEndpoints(_ lists: [[Int]], endpoints: [Int]) -> [[Int]] {
        var seenBy = [Int](repeating: -1, count: lists.count)
        return lists.indices.map { owner in
            var distinct: [Int] = []
            for edge in lists[owner] where seenBy[endpoints[edge]] != owner {
                seenBy[endpoints[edge]] = owner
                distinct.append(endpoints[edge])
            }
            return distinct
        }
    }
}
