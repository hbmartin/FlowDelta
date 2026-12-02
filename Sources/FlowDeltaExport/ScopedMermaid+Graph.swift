import FlowDeltaCore

/// A function delta's nodes and edges as a scoped Mermaid diagram reads them: nodes in source order, and control and
/// data edges between node positions, each taken from the target graph, or the base graph when only it has the edge.
struct ScopedMermaidGraph {
    struct Node {
        let delta: FlowNodeDelta
        let node: FlowNode
    }

    struct Edge {
        let source: Int
        let target: Int
        let kind: FlowEdgeKind
        let label: String?
        let id: StableID
    }

    /// The nodes, sorted by source order, then ID.
    let nodes: [Node]
    /// The edges between `nodes` positions, sorted by source, target and ID.
    let edges: [Edge]
    /// Each node's neighbors along an edge in either direction.
    let neighbors: [[Int]]

    init(_ function: FunctionFlowDelta) {
        let nodes = function.nodes
            .compactMap { delta in (delta.new ?? delta.old).map { Node(delta: delta, node: $0) } }
            .sorted { ($0.node.sourceOrder, $0.delta.id) < ($1.node.sourceOrder, $1.delta.id) }
        var oldPositions: [StableID: Int] = [:]
        var newPositions: [StableID: Int] = [:]
        for (position, node) in nodes.enumerated() {
            if let old = node.delta.old {
                oldPositions[old.id] = position
            }
            if let new = node.delta.new {
                newPositions[new.id] = position
            }
        }
        var edges: [Edge] = function.edges.compactMap { delta in
            guard let edge = delta.new ?? delta.old else { return nil }
            let positions = delta.new == nil ? oldPositions : newPositions
            guard let source = positions[edge.source], let target = positions[edge.target] else { return nil }
            return Edge(source: source, target: target, kind: edge.kind, label: edge.label, id: delta.id)
        }
        edges += (function.dataFlow?.edges ?? []).compactMap { delta in
            guard let edge = delta.new ?? delta.old else { return nil }
            let positions = delta.new == nil ? oldPositions : newPositions
            guard let source = positions[edge.definition], let target = positions[edge.use] else { return nil }
            return Edge(source: source, target: target, kind: .dataDependency, label: edge.symbol, id: delta.id)
        }
        var neighbors = Array(repeating: [Int](), count: nodes.count)
        for edge in edges {
            neighbors[edge.source].append(edge.target)
            neighbors[edge.target].append(edge.source)
        }
        self.nodes = nodes
        self.edges = edges.sorted { ($0.source, $0.target, $0.id) < ($1.source, $1.target, $1.id) }
        self.neighbors = neighbors
    }

    /// The positions at most `hops` edges from a position in `focus`, in either direction.
    func positions(within hops: Int, of focus: [Int]) -> Set<Int> {
        var reached = Set(focus)
        var frontier = focus
        for _ in 0 ..< max(hops, 0) {
            guard !frontier.isEmpty else { break }
            var next: [Int] = []
            for position in frontier {
                for neighbor in neighbors[position] where reached.insert(neighbor).inserted {
                    next.append(neighbor)
                }
            }
            frontier = next
        }
        return reached
    }

    /// For each position in `members`, the first position of its connected run within `members`; nil elsewhere.
    func runs(of members: Set<Int>) -> [Int?] {
        var first = [Int?](repeating: nil, count: nodes.count)
        for start in nodes.indices where members.contains(start) && first[start] == nil {
            first[start] = start
            var pending = [start]
            while let position = pending.popLast() {
                for neighbor in neighbors[position] where members.contains(neighbor) && first[neighbor] == nil {
                    first[neighbor] = start
                    pending.append(neighbor)
                }
            }
        }
        return first
    }
}
