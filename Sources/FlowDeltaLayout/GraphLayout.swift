#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct GraphLayoutConfiguration: Sendable, Hashable {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat
    /// The distance between back-edge lanes, and between a waypoint and its neighbors in a rank.
    public var backEdgeLaneSpacing: CGFloat
    public var contentInsets: CGFloat
    public var defaultNodeSize: CGSize

    public init(
        horizontalSpacing: CGFloat = 44,
        verticalSpacing: CGFloat = 72,
        backEdgeLaneSpacing: CGFloat = 24,
        contentInsets: CGFloat = 36,
        defaultNodeSize: CGSize = CGSize(width: 180, height: 64)
    ) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.backEdgeLaneSpacing = backEdgeLaneSpacing
        self.contentInsets = contentInsets
        self.defaultNodeSize = defaultNodeSize
    }
}

public struct EdgeRoute: Sendable, Hashable, Identifiable {
    public let id: StableID
    /// The route's corners in order, from the source to the target. Control-edge routes are orthogonal.
    public let points: [CGPoint]
    /// Whether the edge closes a cycle and is drawn against the flow: a loop's back edge, an edge into a cycle with
    /// more than one entry, an edge that closes a cycle among unreachable nodes, or a self-loop.
    public let isBackEdge: Bool

    public init(id: StableID, points: [CGPoint], isBackEdge: Bool) {
        self.id = id
        self.points = points
        self.isBackEdge = isBackEdge
    }
}

public struct GraphLayoutResult: Sendable, Hashable {
    public let nodeFrames: [StableID: CGRect]
    public let edgeRoutes: [StableID: EdgeRoute]
    public let contentSize: CGSize
    public let ranks: [StableID: Int]

    public init(
        nodeFrames: [StableID: CGRect],
        edgeRoutes: [StableID: EdgeRoute],
        contentSize: CGSize,
        ranks: [StableID: Int]
    ) {
        self.nodeFrames = nodeFrames
        self.edgeRoutes = edgeRoutes
        self.contentSize = contentSize
        self.ranks = ranks
    }
}

/// A layered layout for control-flow graphs.
///
/// 1. **Cycles.** Loop back edges come from `LoopForest`; irreducible edges and cycles among unreachable nodes are
///    broken too (see `LayoutGraph`). These edges are drawn against the flow, in lanes left of the nodes.
/// 2. **Ranks.** Longest-path ranks, with unreachable nodes moved next to their successors. Each rank's row starts
///    `verticalSpacing` below the previous row's tallest node, and nodes are centered vertically in their row.
/// 3. **Order.** A forward edge that spans several ranks gets a waypoint in each rank it passes. Layers start in
///    seed order (source order, then ID) and median sweeps reorder them to reduce crossings, keeping the order with
///    the fewest crossings seen. When that order lists anchored nodes against their anchors' left-to-right order,
///    the sweeps run again seeded by the anchors, and anchored nodes keep the anchors' order in every layer.
/// 4. **Placement.** Medians of placed neighbors, then an order-preserving compaction (see `horizontalCenters`).
///    The result is shifted so the leftmost node or waypoint starts at the content inset plus one
///    `backEdgeLaneSpacing` per lane. With anchors, anchored nodes keep their anchored centers and the layout only
///    shifts right, as far as it must to keep that margin. Laying a graph out again with its own centers as anchors
///    therefore keeps every frame, and repeated anchored layouts do not drift.
/// 5. **Routes.** Orthogonal, through the waypoints, with lanes nested by span; see `EdgeRouter`.
///
/// Data-dependency edges take no part in ranking or ordering; they keep the 0.3 elbow between their nodes. The
/// output depends only on the graph's content, not on the order of its arrays.
public struct DominatorAnchoredLayout: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Layout")
    static let crossingReductionRounds = 4
    public let configuration: GraphLayoutConfiguration

    public init(configuration: GraphLayoutConfiguration = .init()) {
        self.configuration = configuration
    }

    public func layout(
        graph: ControlFlowGraph,
        nodeSizes: [StableID: CGSize] = [:],
        anchors: [StableID: CGPoint] = [:]
    ) -> GraphLayoutResult {
        let prepared = LayoutGraph(
            graph,
            nodeSizes: nodeSizes,
            defaultSize: configuration.defaultNodeSize,
            anchors: anchors
        )
        guard prepared.nodeCount > 0 else {
            let side = 2 * configuration.contentInsets
            return GraphLayoutResult(
                nodeFrames: [:],
                edgeRoutes: [:],
                contentSize: CGSize(width: side, height: side),
                ranks: [:]
            )
        }
        let terminalIDs: Set<StableID> = [graph.exitID, graph.errorExitID]
        let sharedExitLanes = SharedExitLanes(prepared, terminalIDs: terminalIDs)
        let layered = orderedLayers(prepared, sharedExitLanes: sharedExitLanes.byEdge)
        let lanes = BackEdgeLanes(prepared)
        let centers = placedCenters(prepared, layered, laneCount: lanes.count)
        let rightmost = zip(centers, layered.widths).map { $0 + $1 / 2 }.max() ?? configuration.contentInsets
        let rows = rows(prepared)
        let frames = prepared.nodeIDs.indices.map { node in
            let size = prepared.sizes[node]
            let rank = prepared.ranks[node]
            return CGRect(
                x: centers[node] - size.width / 2,
                y: rows.tops[rank] + (rows.bottoms[rank] - rows.tops[rank] - size.height) / 2,
                width: size.width,
                height: size.height
            )
        }
        let router = EdgeRouter(
            graph: prepared,
            layered: layered,
            lanes: lanes,
            sharedExitLanes: sharedExitLanes,
            configuration: configuration,
            centers: centers,
            frames: frames,
            rightmost: rightmost,
            rowTops: rows.tops,
            rowBottoms: rows.bottoms
        )
        let result = assemble(graph, prepared, frames: frames, router: router, laneCount: lanes.count)
        Self.logger.debug(
            "Laid out \(prepared.nodeCount) nodes, \(layered.itemCount - prepared.nodeCount) waypoints, \(rows.tops.count) ranks"
        )
        return result
    }

    /// The layers after crossing reduction. The order found without anchors is kept when it already lists anchored
    /// nodes in their anchors' order, as it does for a graph re-laid out with its own centers; otherwise the sweeps
    /// run again, seeded by the anchors and keeping their order.
    private func orderedLayers(_ prepared: LayoutGraph, sharedExitLanes: [Int: Int]) -> LayeredGraph {
        var layered = LayeredGraph(prepared, respectingAnchors: false, sharedExitLanes: sharedExitLanes)
        layered.reduceCrossings(rounds: Self.crossingReductionRounds)
        guard prepared.anchorX.contains(where: { $0 != nil }), !layered.agrees(withAnchors: prepared.anchorX) else {
            return layered
        }
        var anchored = LayeredGraph(prepared, respectingAnchors: true, sharedExitLanes: sharedExitLanes)
        anchored.reduceCrossings(rounds: Self.crossingReductionRounds)
        return anchored
    }

    /// Item centers, shifted so the leftmost item starts at the inset plus the lane allowance. With anchors, the
    /// layout only shifts right.
    private func placedCenters(_ prepared: LayoutGraph, _ layered: LayeredGraph, laneCount: Int) -> [CGFloat] {
        let centers = layered.horizontalCenters(
            nodeSpacing: configuration.horizontalSpacing,
            edgeSpacing: configuration.backEdgeLaneSpacing,
            anchorX: prepared.anchorX
        )
        let margin = configuration.contentInsets + CGFloat(laneCount) * configuration.backEdgeLaneSpacing
        let leftmost = zip(centers, layered.widths).map { $0 - $1 / 2 }.min() ?? margin
        let shift = prepared.anchorX.contains { $0 != nil } ? max(0, margin - leftmost) : margin - leftmost
        return shift == 0 ? centers : centers.map { $0 + shift }
    }

    /// Each rank's row: it starts `verticalSpacing` below the previous row's tallest node.
    private func rows(_ prepared: LayoutGraph) -> (tops: [CGFloat], bottoms: [CGFloat]) {
        var heights = [CGFloat](repeating: 0, count: (prepared.ranks.max() ?? 0) + 1)
        for (node, rank) in prepared.ranks.enumerated() {
            heights[rank] = max(heights[rank], prepared.sizes[node].height)
        }
        var tops: [CGFloat] = []
        var bottoms: [CGFloat] = []
        var top = configuration.contentInsets
        for height in heights {
            tops.append(top)
            bottoms.append(top + height)
            top += height + configuration.verticalSpacing
        }
        return (tops, bottoms)
    }

    private func assemble(
        _ graph: ControlFlowGraph,
        _ prepared: LayoutGraph,
        frames: [CGRect],
        router: EdgeRouter,
        laneCount: Int
    ) -> GraphLayoutResult {
        var nodeFrames: [StableID: CGRect] = [:]
        var ranks: [StableID: Int] = [:]
        nodeFrames.reserveCapacity(frames.count)
        ranks.reserveCapacity(frames.count)
        for (node, id) in prepared.nodeIDs.enumerated() {
            nodeFrames[id] = frames[node]
            ranks[id] = prepared.ranks[node]
        }
        var maximumX = configuration.contentInsets + CGFloat(laneCount) * configuration.backEdgeLaneSpacing
        var maximumY = configuration.contentInsets
        for frame in frames {
            maximumX = max(maximumX, frame.maxX)
            maximumY = max(maximumY, frame.maxY)
        }
        var routes: [StableID: EdgeRoute] = [:]
        for (edge, flowEdge) in prepared.edges.enumerated() {
            let points = router.route(edge)
            for point in points {
                maximumX = max(maximumX, point.x)
                maximumY = max(maximumY, point.y)
            }
            routes[flowEdge.id] = EdgeRoute(id: flowEdge.id, points: points, isBackEdge: prepared.isReversed[edge])
        }
        for edge in graph.edges where edge.kind == .dataDependency {
            guard let source = nodeFrames[edge.source], let target = nodeFrames[edge.target] else { continue }
            routes[edge.id] = EdgeRoute(
                id: edge.id,
                points: EdgeRouter.dataRoute(from: source, to: target),
                isBackEdge: false
            )
        }
        return GraphLayoutResult(
            nodeFrames: nodeFrames,
            edgeRoutes: routes,
            contentSize: CGSize(
                width: maximumX + configuration.contentInsets,
                height: maximumY + configuration.contentInsets
            ),
            ranks: ranks
        )
    }
}
