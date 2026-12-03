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
    /// The distance between back-edge lanes, and between a waypoint and its neighbors in a rank. Data-dependency
    /// lanes run half as far apart, and at least 8 points.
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
    /// The route's corners in order, from the source to the target. Every route is orthogonal.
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
///    broken too (see `LayoutGraph`). These edges are drawn against the flow, in lanes beside the nodes.
/// 2. **Ranks.** Longest-path ranks, with unreachable nodes moved next to their successors. Each rank's row starts
///    `verticalSpacing` below the previous row's tallest node, or further when the routes in the gap need more
///    tracks than fit (see `rows`), and nodes are centered vertically in their row.
/// 3. **Order.** A forward edge that spans several ranks gets a waypoint in each rank it passes. Layers start in
///    seed order (source order, then ID) and median sweeps reorder them to reduce crossings, keeping the order with
///    the fewest crossings seen. When that order lists anchored nodes against their anchors' left-to-right order,
///    the sweeps run again seeded by the anchors, and anchored nodes keep the anchors' order in every layer.
/// 4. **Placement.** Medians of placed neighbors, then an order-preserving compaction, then each long edge's
///    waypoints straightened into a column of their own (see `horizontalCenters`). Each lane then takes the side,
///    left or right, where its turns cross fewer routes (see `SideLanes`), and the result is shifted so the leftmost
///    node or waypoint starts at the content inset plus the room the left lanes take. With anchors, anchored nodes
///    keep their anchored centers and the layout only shifts right, as far as it must to keep that margin. Laying a
///    graph out again with its own centers as anchors therefore keeps every frame, and repeated anchored layouts do
///    not drift.
/// 5. **Routes.** Orthogonal, through the waypoints, with lanes nested by span on each side. Every turn between
///    ranks lies on a track of its gap, ordered so that routes sharing neither a source nor a target never run
///    along each other or turn on each other's lines (see `RouteChannels` and `EdgeRouter`).
///
/// Data-dependency edges take no part in ranking or ordering. They are routed with the control edges, beside the
/// centers where control edges leave and enter, through data lanes right of the nodes and outside every other lane
/// when their ranks are not adjacent, so a dotted dependency never hides under a solid edge and never moves a node
/// sideways (see `DataDependencies`). The output depends only on the graph's content, not on the order of its arrays.
public struct DominatorAnchoredLayout: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Layout")
    static let crossingReductionRounds = 4
    /// The least distance between two tracks in a gap, unless half the vertical spacing is less.
    static let minimumTrackSpacing: CGFloat = 8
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
        let placed = layered.horizontalCenters(
            nodeSpacing: configuration.horizontalSpacing,
            edgeSpacing: configuration.backEdgeLaneSpacing,
            anchorX: prepared.anchorX
        )
        let sides = sideRoutes(
            prepared,
            layered,
            placed: placed,
            corridors: sharedExitLanes,
            dependencies: DataDependencies(graph, prepared, layered: layered)
        )
        let centers = sides.centers
        let sideX = sides.sideX
        let channels = RouteChannels(
            graph: prepared,
            layered: layered,
            centers: centers,
            laneX: { sideX[$0] ?? 0 },
            corridorX: { sideX[$0] },
            data: sides.data
        )
        let selfLoops = SelfLoopReach(prepared, layered: layered, centers: centers, configuration: configuration)
        let rows = rows(prepared, trackCounts: channels.trackCounts, selfLoops: selfLoops)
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
            channels: channels,
            sideX: sideX,
            data: sides.data,
            selfLoops: selfLoops,
            centers: centers,
            frames: frames,
            bands: rows.bands
        )
        let result = assemble(prepared, frames: frames, router: router, margin: sides.margin)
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

    /// The lanes beside the nodes: the centers shifted right of the left lanes, each control edge's lane or corridor
    /// x, each data dependency's route, and where the nodes may start on the left.
    private func sideRoutes(
        _ prepared: LayoutGraph,
        _ layered: LayeredGraph,
        placed: [CGFloat],
        corridors: SharedExitLanes,
        dependencies: DataDependencies
    ) -> (centers: [CGFloat], sideX: [CGFloat?], data: DataRoutes, margin: CGFloat) {
        let ports = DataPorts(prepared)
        let control = prepared.edges.indices.filter {
            prepared.isReversed[$0] && prepared.sources[$0] != prepared.targets[$0]
        }
        let requests = control.map { edge in
            let source = prepared.sources[edge]
            let target = prepared.targets[edge]
            return LaneRequest(
                edge: edge,
                source: source,
                target: target,
                sourceRank: prepared.ranks[source],
                targetRank: prepared.ranks[target],
                ends: (placed[source], placed[target])
            )
        }
        let offset = prepared.edges.count
        let lanes = SideLanes(
            control: requests,
            data: dependencies.laneRequests(offset: offset, ranks: prepared.ranks, centers: placed, ports: ports),
            edgeCount: offset + dependencies.count,
            crossings: LaneCrossings(prepared, layered: layered, centers: placed, corridors: corridors)
        )
        let margin = configuration.contentInsets + lanes.leftWidth(configuration)
        let centers = shifted(placed, prepared, layered, margin: margin)
        let rightmost = zip(centers, layered.widths).map { $0 + $1 / 2 }.max() ?? configuration.contentInsets
        let rightBase = corridors.outside(rightmost: rightmost, configuration: configuration)
        func laneX(_ edge: Int) -> CGFloat? {
            lanes.x(of: edge, nodesLeft: margin, rightBase: rightBase, configuration: configuration)
        }
        let sideX = prepared.edges.indices.map { edge in
            laneX(edge) ?? corridors.x(of: edge, rightmost: rightmost, configuration: configuration)
        }
        let data = DataRoutes(dependencies, ports: ports, centers: centers) { laneX(offset + $0) }
        return (centers, sideX, data, margin)
    }

    /// Item centers, shifted so the leftmost item starts at `margin`: the inset plus the room the left lanes take.
    /// With anchors, the layout only shifts right.
    private func shifted(
        _ centers: [CGFloat],
        _ prepared: LayoutGraph,
        _ layered: LayeredGraph,
        margin: CGFloat
    ) -> [CGFloat] {
        let leftmost = zip(centers, layered.widths).map { $0 - $1 / 2 }.min() ?? margin
        let shift = prepared.anchorX.contains { $0 != nil } ? max(0, margin - leftmost) : margin - leftmost
        return shift == 0 ? centers : centers.map { $0 + shift }
    }

    /// Each rank's row, and where the tracks lie in each gap between rows.
    ///
    /// A row starts `verticalSpacing` below the previous row's tallest node, or further when the gap's tracks need
    /// it: tracks are spread evenly between whatever self-loops reach into the gap, at least
    /// `minimumTrackSpacing` apart. The first row likewise moves down when the tracks above it need more room than
    /// the inset gives.
    private func rows(
        _ prepared: LayoutGraph,
        trackCounts: [Int],
        selfLoops: SelfLoopReach
    ) -> (tops: [CGFloat], bottoms: [CGFloat], bands: [(low: CGFloat, step: CGFloat)]) {
        let rankCount = (prepared.ranks.max() ?? 0) + 1
        var heights = [CGFloat](repeating: 0, count: rankCount)
        for (node, rank) in prepared.ranks.enumerated() {
            heights[rank] = max(heights[rank], prepared.sizes[node].height)
        }
        // How far self-loops reach into the gap below each rank (`below`) and above it (`above`).
        var below = [CGFloat](repeating: 0, count: rankCount)
        var above = below
        for (node, rank) in prepared.ranks.enumerated() {
            let slack = (heights[rank] - prepared.sizes[node].height) / 2
            below[rank] = max(below[rank], selfLoops.below[node] - slack)
            above[rank] = max(above[rank], selfLoops.above[node] - slack)
        }
        let half = configuration.verticalSpacing / 2
        let spacing = min(Self.minimumTrackSpacing, half)
        func room(_ gap: Int, base: CGFloat, reserved: CGFloat) -> CGFloat {
            trackCounts[gap] == 0 ? base : max(base, reserved + CGFloat(trackCounts[gap] + 1) * spacing)
        }
        let topBase = min(half, configuration.contentInsets)
        let topRoom = room(0, base: topBase, reserved: above[0])
        var tops: [CGFloat] = []
        var bottoms: [CGFloat] = []
        var bands: [(low: CGFloat, step: CGFloat)] = []
        var top = configuration.contentInsets + topRoom - topBase
        bands.append(Self.band(from: top - topRoom, to: top - above[0], tracks: trackCounts[0]))
        for rank in 0 ..< rankCount {
            tops.append(top)
            bottoms.append(top + heights[rank])
            let isLast = rank + 1 == rankCount
            let reserved = below[rank] + (isLast ? 0 : above[rank + 1])
            let gap = room(rank + 1, base: isLast ? half : configuration.verticalSpacing, reserved: reserved)
            let bandTop = bottoms[rank] + below[rank]
            let bandBottom = bottoms[rank] + gap - (isLast ? 0 : above[rank + 1])
            bands.append(Self.band(from: bandTop, to: bandBottom, tracks: trackCounts[rank + 1]))
            top = bottoms[rank] + gap
        }
        return (tops, bottoms, bands)
    }

    private static func band(from low: CGFloat, to high: CGFloat, tracks: Int) -> (low: CGFloat, step: CGFloat) {
        (low, max(0, high - low) / CGFloat(tracks + 1))
    }

    private func assemble(
        _ prepared: LayoutGraph,
        frames: [CGRect],
        router: EdgeRouter,
        margin: CGFloat
    ) -> GraphLayoutResult {
        var nodeFrames: [StableID: CGRect] = [:]
        var ranks: [StableID: Int] = [:]
        nodeFrames.reserveCapacity(frames.count)
        ranks.reserveCapacity(frames.count)
        for (node, id) in prepared.nodeIDs.enumerated() {
            nodeFrames[id] = frames[node]
            ranks[id] = prepared.ranks[node]
        }
        var maximumX = margin
        var maximumY = configuration.contentInsets
        for frame in frames {
            maximumX = max(maximumX, frame.maxX)
            maximumY = max(maximumY, frame.maxY)
        }
        var routes: [StableID: EdgeRoute] = [:]
        let dependencies = router.data.dependencies
        let all = prepared.edges.map(\.id) + dependencies.ids
        for (edge, id) in all.enumerated() {
            let isControl = edge < prepared.edges.count
            let points = isControl ? router.route(edge) : router.dataRoute(edge - prepared.edges.count)
            for point in points {
                maximumX = max(maximumX, point.x)
                maximumY = max(maximumY, point.y)
            }
            routes[id] = EdgeRoute(id: id, points: points, isBackEdge: isControl && prepared.isReversed[edge])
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
