#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import Foundation

/// The data dependencies between nodes of the graph, in canonical order, and how each is drawn.
///
/// Data dependencies take no part in ranking or ordering. A dependency between two nodes side by side in a rank
/// runs straight between their facing sides. Any other leaves its source's bottom and enters its target's top a
/// quarter of the node's width from the center (see `DataPorts`), so it never shares a vertical with a control
/// edge, which leaves and enters at the center. Between adjacent ranks it turns on a track of the gap between, like
/// any route; between ranks that are not adjacent it runs through a data lane right of the nodes (see `SideLanes`).
struct DataDependencies {
    enum Shape {
        /// Straight between the facing sides of two nodes next to each other in a rank.
        case beside
        /// Across the gap between adjacent ranks.
        case gap
        /// Through a lane beside the nodes.
        case lane
    }

    let ids: [StableID]
    let sources: [Int]
    let targets: [Int]
    let shapes: [Shape]
    /// Whether another dependency follows the reverse direction between these adjacent nodes.
    let reciprocal: [Bool]

    private struct Pair: Hashable {
        let source: Int
        let target: Int
    }

    init(_ graph: ControlFlowGraph, _ prepared: LayoutGraph, layered: LayeredGraph) {
        var positions: [StableID: Int] = [:]
        positions.reserveCapacity(prepared.nodeIDs.count)
        for (position, id) in prepared.nodeIDs.enumerated() {
            positions[id] = position
        }
        var found: [(source: Int, target: Int, id: StableID)] = []
        for edge in graph.edges where edge.kind == .dataDependency {
            guard let source = positions[edge.source], let target = positions[edge.target] else { continue }
            found.append((source, target, edge.id))
        }
        found.sort { ($0.source, $0.target, $0.id) < ($1.source, $1.target, $1.id) }
        ids = found.map(\.id)
        sources = found.map(\.source)
        targets = found.map(\.target)
        shapes = found.map { source, target, _ in
            let sourceRank = prepared.ranks[source]
            let targetRank = prepared.ranks[target]
            if source != target, sourceRank == targetRank, abs(layered.slots[source] - layered.slots[target]) == 1 {
                return .beside
            }
            return targetRank == sourceRank + 1 ? .gap : .lane
        }
        let pairs = Set(found.map { Pair(source: $0.source, target: $0.target) })
        reciprocal = found.map { pairs.contains(Pair(source: $0.target, target: $0.source)) }
    }

    var count: Int {
        ids.count
    }

    /// The lane requests of the dependencies drawn through lanes, measured on `centers`; `offset` is the index of
    /// the first dependency among the routed edges.
    func laneRequests(offset: Int, ranks: [Int], centers: [CGFloat], ports: DataPorts) -> [LaneRequest] {
        ids.indices.filter { shapes[$0] == .lane }.map { dependency in
            let source = sources[dependency]
            let target = targets[dependency]
            return LaneRequest(
                edge: offset + dependency,
                source: source,
                target: target,
                sourceRank: ranks[source],
                targetRank: ranks[target],
                ends: (ports.x(of: source, centers: centers), ports.x(of: target, centers: centers))
            )
        }
    }
}

/// Where data dependencies leave and enter each node: a quarter of its width right of its center, toward the data
/// lanes, or an eighth for a node with a self-loop, whose route holds the quarter.
struct DataPorts {
    private let offsets: [CGFloat]

    init(_ graph: LayoutGraph) {
        var hasSelfLoop = [Bool](repeating: false, count: graph.nodeIDs.count)
        for edge in graph.edges.indices where graph.sources[edge] == graph.targets[edge] {
            hasSelfLoop[graph.sources[edge]] = true
        }
        offsets = graph.sizes.indices.map { graph.sizes[$0].width / (hasSelfLoop[$0] ? 8 : 4) }
    }

    func x(of node: Int, centers: [CGFloat]) -> CGFloat {
        centers[node] + offsets[node]
    }
}

/// Where each data dependency's route runs once the nodes are placed.
struct DataRoutes {
    let dependencies: DataDependencies
    /// Where each route leaves its source's bottom.
    let exitX: [CGFloat]
    /// Where each route enters its target's top.
    let entryX: [CGFloat]
    /// Each route's lane, or nil.
    let laneX: [CGFloat?]

    /// The routes on shifted `centers`; `lane` gives each dependency's lane x, by its index among the dependencies.
    init(_ dependencies: DataDependencies, ports: DataPorts, centers: [CGFloat], lane: (Int) -> CGFloat?) {
        self.dependencies = dependencies
        let exits = dependencies.sources.map { ports.x(of: $0, centers: centers) }
        exitX = exits
        entryX = dependencies.ids.indices.map { dependency in
            let x = ports.x(of: dependencies.targets[dependency], centers: centers)
            return dependencies.shapes[dependency] == .gap ? RouteChannels.snapped(x, to: exits[dependency]) : x
        }
        laneX = dependencies.ids.indices.map { dependencies.shapes[$0] == .lane ? lane($0) : nil }
    }
}
