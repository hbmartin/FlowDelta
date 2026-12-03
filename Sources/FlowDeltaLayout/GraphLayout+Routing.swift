#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import Foundation

/// Vertical lanes left of the nodes for the edges drawn against the flow, other than self-loops.
///
/// Edges take lanes in order of the ranks they span, shortest first, and each takes the lane nearest the nodes that
/// no edge with an overlapping rank range holds. An inner loop's edge therefore runs nearer the nodes than the loop
/// around it, and loops whose ranks do not overlap share a lane. Edges that span as many ranks go in order of their
/// source's x, then their target's: of two edges that leave one rank for one rank, the one whose source is nearer
/// the lanes takes the inner lane, so the other's drop to its lane does not cross the first's run. This order is
/// the one with the fewest crossings, since edges spanning as many ranks cross between themselves only where they
/// share both ranks.
struct BackEdgeLanes {
    /// Each control edge's lane, counted outward from the nodes, or -1.
    let lanes: [Int]
    let count: Int

    /// - Parameter centers: each item's center x; only their order matters.
    init(_ graph: LayoutGraph, centers: [CGFloat]) {
        let ranks = graph.ranks
        let laneEdges = graph.edges.indices.filter { graph.isReversed[$0] && graph.sources[$0] != graph.targets[$0] }
        func range(_ edge: Int) -> ClosedRange<Int> {
            let source = ranks[graph.sources[edge]]
            let target = ranks[graph.targets[edge]]
            return min(source, target) ... max(source, target)
        }
        var lanes = [Int](repeating: -1, count: graph.edges.count)
        var occupied: [[ClosedRange<Int>]] = []
        let bySpan = laneEdges.map { edge in
            (edge: edge, range: range(edge), ends: (centers[graph.sources[edge]], centers[graph.targets[edge]]))
        }
        .sorted { ($0.range.count, $0.ends.0, $0.ends.1, $0.edge) < ($1.range.count, $1.ends.0, $1.ends.1, $1.edge) }
        for (edge, range, _) in bySpan {
            if let free = occupied.firstIndex(where: { lane in !lane.contains { $0.overlaps(range) } }) {
                occupied[free].append(range)
                lanes[edge] = free
            } else {
                lanes[edge] = occupied.count
                occupied.append([range])
            }
        }
        self.lanes = lanes
        count = occupied.count
    }

    /// The x of an edge's lane.
    func x(of edge: Int, configuration: GraphLayoutConfiguration) -> CGFloat {
        configuration.contentInsets + CGFloat(count - 1 - lanes[edge]) * configuration.backEdgeLaneSpacing
    }
}

/// Long edges to the same terminal share a corridor beyond the rightmost column.
struct SharedExitLanes {
    let byEdge: [Int: Int]

    init(_ graph: LayoutGraph, terminalIDs: Set<StableID>) {
        var arrivals: [Int: [Int]] = [:]
        for edge in graph.edges.indices where !graph.isReversed[edge] {
            let target = graph.targets[edge]
            guard terminalIDs.contains(graph.nodeIDs[target]),
                  graph.ranks[target] - graph.ranks[graph.sources[edge]] > 1
            else { continue }
            arrivals[target, default: []].append(edge)
        }
        let targets = arrivals.keys.filter { arrivals[$0, default: []].count > 1 }.sorted()
        byEdge = Dictionary(uniqueKeysWithValues: targets.enumerated().flatMap { lane, target in
            arrivals[target, default: []].map { ($0, lane) }
        })
    }

    /// The x of an edge's corridor, or nil when the edge has none.
    func x(of edge: Int, rightmost: CGFloat, configuration: GraphLayoutConfiguration) -> CGFloat? {
        byEdge[edge].map { rightmost + CGFloat($0 + 1) * max(4, configuration.backEdgeLaneSpacing) }
    }
}

/// How far each self-loop reaches from its node: to the right, up and down. It reaches at most 12 points, half the
/// room to the next node on its right, and half the gap above or below.
struct SelfLoopReach {
    /// Each node's reach to the right; 0 for a node without a self-loop.
    let side: [CGFloat]
    let above: [CGFloat]
    let below: [CGFloat]

    init(_ graph: LayoutGraph, layered: LayeredGraph, centers: [CGFloat], configuration: GraphLayoutConfiguration) {
        var side = [CGFloat](repeating: 0, count: graph.nodeCount)
        var above = side
        var below = side
        let lastRank = graph.ranks.max() ?? 0
        for edge in graph.edges.indices where graph.sources[edge] == graph.targets[edge] {
            let node = graph.sources[edge]
            let rank = graph.ranks[node]
            let right = centers[node] + layered.widths[node] / 2
            let next = layered.layers[rank].dropFirst(layered.slots[node] + 1).first(where: layered.isNode)
            let room = next.map { (centers[$0] - layered.widths[$0] / 2 - right) / 2 } ?? 12
            let reach = max(0, min(12, room))
            let upper = rank == 0 ? configuration.contentInsets : configuration.verticalSpacing
            let lower = rank == lastRank ? configuration.contentInsets : configuration.verticalSpacing
            side[node] = reach
            above[node] = min(reach, max(0, upper) / 2)
            below[node] = min(reach, max(0, lower) / 2)
        }
        self.side = side
        self.above = above
        self.below = below
    }
}

/// Orthogonal routes for a placed layered graph.
///
/// - A forward edge leaves the bottom center of its source, turns on its run's track in each gap where its next
///   waypoint (or its target) is not straight below, and enters its target's top center. Between gaps it runs
///   straight down through its waypoints, which hold a slot of their own in each rank they pass, so it never crosses
///   a node.
/// - An edge drawn against the flow leaves its source's bottom center, runs left to its lane in the gap below the
///   source's rank, up the lane, and right in the gap above the target's rank to the target's top center.
/// - An edge in a shared corridor runs right to the corridor below its source's rank, down it, and left above the
///   terminal's rank.
/// - A run split to break a cycle of contacts turns down a dogleg between its halves (see `ChannelTracks`).
/// - A self-loop runs around the node's right side.
struct EdgeRouter {
    let graph: LayoutGraph
    let layered: LayeredGraph
    let channels: RouteChannels
    /// Each control edge's lane or corridor x, or nil.
    let sideX: [CGFloat?]
    let selfLoops: SelfLoopReach
    /// Each item's center x, shifted into place.
    let centers: [CGFloat]
    /// Each node's frame, by position.
    let frames: [CGRect]
    /// Where each gap's tracks start, and the distance between them.
    let bands: [(low: CGFloat, step: CGFloat)]

    func route(_ edge: Int) -> [CGPoint] {
        let source = graph.sources[edge]
        let target = graph.targets[edge]
        if source == target {
            return selfLoop(source)
        }
        let places = channels.places[edge]
        let routeX: [CGFloat] = if let side = sideX[edge] {
            // A lane edge into the very next rank has one run, in the gap between, and does not reach its lane.
            places.count == 2 ? [centers[source], side, centers[target]] : [centers[source], centers[target]]
        } else {
            RouteChannels.columns(of: layered.chains[edge], centers: centers)
        }
        var points = [CGPoint(x: routeX[0], y: frames[source].maxY)]
        for (step, place) in places.enumerated() {
            guard let place else { continue }
            points += turn(place, from: routeX[step], to: routeX[step + 1])
        }
        points.append(CGPoint(x: routeX[routeX.count - 1], y: frames[target].minY))
        return Self.simplified(points)
    }

    /// The corners where a route crosses a gap on its run, from the vertical above at `upX` to the vertical below
    /// at `downX`, through the run's dogleg if it has one.
    private func turn(_ place: RouteChannels.Place, from upX: CGFloat, to downX: CGFloat) -> [CGPoint] {
        let assignment = channels.tracks[place.gap][place.run]
        let y = trackY(place.gap, assignment.track)
        guard let dogleg = assignment.dogleg else {
            return [CGPoint(x: upX, y: y), CGPoint(x: downX, y: y)]
        }
        let lowerY = trackY(place.gap, dogleg.track)
        return [
            CGPoint(x: upX, y: y),
            CGPoint(x: dogleg.x, y: y),
            CGPoint(x: dogleg.x, y: lowerY),
            CGPoint(x: downX, y: lowerY)
        ]
    }

    private func trackY(_ gap: Int, _ track: Int) -> CGFloat {
        bands[gap].low + bands[gap].step * CGFloat(track + 1)
    }

    private func selfLoop(_ node: Int) -> [CGPoint] {
        let frame = frames[node]
        let reach = selfLoops.side[node]
        let topY = frame.minY - selfLoops.above[node]
        let bottomY = frame.maxY + selfLoops.below[node]
        let laneX = frame.maxX + reach
        if topY == frame.minY || bottomY == frame.maxY {
            return [
                CGPoint(x: frame.maxX, y: frame.midY + frame.height / 4),
                CGPoint(x: laneX, y: frame.midY + frame.height / 4),
                CGPoint(x: laneX, y: frame.midY - frame.height / 4),
                CGPoint(x: frame.maxX, y: frame.midY - frame.height / 4)
            ]
        }
        let x = frame.midX + frame.width / 4
        return [
            CGPoint(x: x, y: frame.maxY),
            CGPoint(x: x, y: bottomY),
            CGPoint(x: laneX, y: bottomY),
            CGPoint(x: laneX, y: topY),
            CGPoint(x: x, y: topY),
            CGPoint(x: x, y: frame.minY)
        ]
    }

    /// The points without repeats and without middle points of straight runs.
    static func simplified(_ points: [CGPoint]) -> [CGPoint] {
        var result: [CGPoint] = []
        result.reserveCapacity(points.count)
        for point in points where point != result.last {
            if result.count >= 2 {
                let before = result[result.count - 2]
                let middle = result[result.count - 1]
                if (before.x == middle.x && middle.x == point.x) || (before.y == middle.y && middle.y == point.y) {
                    result.removeLast()
                }
            }
            result.append(point)
        }
        return result
    }

    /// The 0.3 elbow for a data dependency: down from the source, across halfway, and down into the target.
    static func dataRoute(from source: CGRect, to target: CGRect) -> [CGPoint] {
        let middleY = (source.maxY + target.minY) / 2
        return [
            CGPoint(x: source.midX, y: source.maxY),
            CGPoint(x: source.midX, y: middleY),
            CGPoint(x: target.midX, y: middleY),
            CGPoint(x: target.midX, y: target.minY)
        ]
    }
}
