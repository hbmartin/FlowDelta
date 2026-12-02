#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import Foundation

/// A graph prepared for layout: its nodes and control edges in canonical order with integer positions, the edges
/// drawn against the flow, and each node's rank.
///
/// **Canonical order.** Nodes are sorted by source order, then ID, and edges by source, target, kind, then ID, so
/// the layout does not depend on the order of the graph's arrays (a decoded graph keeps whatever order it was
/// written in).
///
/// **Edges drawn against the flow.** Among the nodes the entry reaches, these are `LoopForest`'s back edges (whose
/// target dominates their source: the edges 0.3's set-based rule found) and its irreducible edges (retreating edges
/// into a cycle with more than one entry, which 0.3 left forward). Among the nodes the entry cannot reach, they are
/// the edges that a depth-first search over those nodes alone, with roots and successors in canonical order, finds
/// retreating. Removing them leaves the graph acyclic.
///
/// **Ranks.** Each node first takes its longest-path rank from the sources of the acyclic graph. A node the entry
/// cannot reach then moves down to the rank just above its nearest successor, or to the last rank when it has no
/// successor. Dead code, such as the join after a `switch` whose every case returns or an error exit that nothing
/// throws to, therefore sits just above the code it falls into, or among the exits, rather than beside the entry.
/// A reachable node moves only when a dead chain that falls into it is longer than the ranks above it.
struct LayoutGraph {
    let nodeIDs: [StableID]
    let sizes: [CGSize]
    /// Each node's anchored center x, if it has an anchor.
    let anchorX: [CGFloat?]
    /// The control edges between nodes of the graph, in canonical order.
    let edges: [FlowEdge]
    let sources: [Int]
    let targets: [Int]
    /// Whether each control edge is drawn against the flow.
    let isReversed: [Bool]
    let ranks: [Int]

    init(
        _ graph: ControlFlowGraph,
        nodeSizes: [StableID: CGSize],
        defaultSize: CGSize,
        anchors: [StableID: CGPoint]
    ) {
        let canonical = ControlFlowGraph(
            entityID: graph.entityID,
            nodes: graph.nodes,
            edges: graph.edges.sorted { $0.id < $1.id },
            entryID: graph.entryID,
            exitID: graph.exitID,
            errorExitID: graph.errorExitID
        )
        let index = FlowGraphIndex(canonical)
        let dominators = DominatorTree(index, entryID: canonical.entryID, exitIDs: [], direction: .dominators)
        let loops = LoopForest(index, dominators: dominators)
        nodeIDs = index.nodeIDs
        var positions: [StableID: Int] = [:]
        positions.reserveCapacity(nodeIDs.count)
        for (position, id) in nodeIDs.enumerated() {
            positions[id] = position
        }
        sizes = nodeIDs.map { nodeSizes[$0] ?? defaultSize }
        anchorX = nodeIDs.map { anchors[$0]?.x }
        var edges: [FlowEdge] = []
        var sources: [Int] = []
        var targets: [Int] = []
        for edge in index.edges {
            guard let source = positions[edge.source], let target = positions[edge.target] else { continue }
            edges.append(edge)
            sources.append(source)
            targets.append(target)
        }
        self.edges = edges
        self.sources = sources
        self.targets = targets
        let reachable = nodeIDs.map(dominators.isReachable)
        let outgoing = Self.outgoing(sources, nodeCount: nodeIDs.count)
        var reversed = Self.unreachableRetreatingEdges(reachable: reachable, outgoing: outgoing, targets: targets)
        for edge in edges.indices where reachable[sources[edge]] {
            reversed[edge] = loops.backEdgeIDs.contains(edges[edge].id)
                || loops.irreducibleEdgeIDs.contains(edges[edge].id)
        }
        isReversed = reversed
        ranks = Self.ranks(reachable: reachable, outgoing: outgoing, targets: targets, reversed: reversed)
    }

    var nodeCount: Int {
        nodeIDs.count
    }

    /// Each node's outgoing edges, as positions in `edges`.
    private static func outgoing(_ sources: [Int], nodeCount: Int) -> [[Int]] {
        var outgoing = [[Int]](repeating: [], count: nodeCount)
        for (edge, source) in sources.enumerated() {
            outgoing[source].append(edge)
        }
        return outgoing
    }

    /// The edges between unreachable nodes that a depth-first search over the unreachable nodes finds retreating:
    /// edges to a node still on the search's stack, including self-loops.
    private static func unreachableRetreatingEdges(
        reachable: [Bool],
        outgoing: [[Int]],
        targets: [Int]
    ) -> [Bool] {
        var retreating = [Bool](repeating: false, count: targets.count)
        // 0: not visited, 1: on the stack, 2: finished.
        var state = [UInt8](repeating: 0, count: reachable.count)
        var stack: [(node: Int, next: Int)] = []
        for root in reachable.indices where !reachable[root] && state[root] == 0 {
            state[root] = 1
            stack.append((root, 0))
            while let top = stack.last {
                guard top.next < outgoing[top.node].count else {
                    state[top.node] = 2
                    stack.removeLast()
                    continue
                }
                stack[stack.count - 1].next += 1
                let edge = outgoing[top.node][top.next]
                let target = targets[edge]
                guard !reachable[target] else { continue }
                if state[target] == 0 {
                    state[target] = 1
                    stack.append((target, 0))
                } else if state[target] == 1 {
                    retreating[edge] = true
                }
            }
        }
        return retreating
    }

    /// Longest-path ranks over the forward edges, then unreachable nodes moved down next to their successors.
    private static func ranks(reachable: [Bool], outgoing: [[Int]], targets: [Int], reversed: [Bool]) -> [Int] {
        let count = reachable.count
        var waiting = [Int](repeating: 0, count: count)
        for edge in targets.indices where !reversed[edge] {
            waiting[targets[edge]] += 1
        }
        var order = (0 ..< count).filter { waiting[$0] == 0 }
        order.reserveCapacity(count)
        var next = 0
        while next < order.count {
            for edge in outgoing[order[next]] where !reversed[edge] {
                waiting[targets[edge]] -= 1
                if waiting[targets[edge]] == 0 {
                    order.append(targets[edge])
                }
            }
            next += 1
        }
        var ranks = [Int](repeating: 0, count: count)
        for node in order {
            for edge in outgoing[node] where !reversed[edge] {
                ranks[targets[edge]] = max(ranks[targets[edge]], ranks[node] + 1)
            }
        }
        let last = ranks.max() ?? 0
        for node in order.reversed() where !reachable[node] {
            var nearest = Int.max
            for edge in outgoing[node] where !reversed[edge] {
                nearest = min(nearest, ranks[targets[edge]])
            }
            ranks[node] = nearest == .max ? last : nearest - 1
        }
        return ranks
    }
}
