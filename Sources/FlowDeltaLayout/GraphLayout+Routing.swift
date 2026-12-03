#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import Foundation

/// Vertical lanes left of the nodes for the edges drawn against the flow, other than self-loops.
///
/// Edges take lanes in order of the ranks they span, shortest first, and each takes the lane nearest the nodes that
/// no edge with an overlapping rank range holds. An inner loop's edge therefore runs nearer the nodes than the loop
/// around it, and loops whose ranks do not overlap share a lane.
///
/// Where several lane edges leave one rank, or enter one, their horizontal runs sit at different depths in the
/// gap: the edge in the inner lane runs nearest the row, so nested routes do not cross.
struct BackEdgeLanes {
    /// Each control edge's lane, counted outward from the nodes, or -1.
    let lanes: [Int]
    let count: Int
    /// Each lane edge's place among the lane edges leaving its source's rank, innermost lane first.
    let exitSlots: [Int]
    /// How many lane edges leave each rank.
    let exitCounts: [Int]
    /// Each lane edge's place among the lane edges entering its target's rank, innermost lane first.
    let entrySlots: [Int]
    /// How many lane edges enter each rank.
    let entryCounts: [Int]

    init(_ graph: LayoutGraph) {
        let ranks = graph.ranks
        let laneEdges = graph.edges.indices.filter { graph.isReversed[$0] && graph.sources[$0] != graph.targets[$0] }
        func range(_ edge: Int) -> ClosedRange<Int> {
            let source = ranks[graph.sources[edge]]
            let target = ranks[graph.targets[edge]]
            return min(source, target) ... max(source, target)
        }
        var lanes = [Int](repeating: -1, count: graph.edges.count)
        var occupied: [[ClosedRange<Int>]] = []
        let bySpan = laneEdges.map { (edge: $0, range: range($0)) }
            .sorted { ($0.range.count, $0.edge) < ($1.range.count, $1.edge) }
        for (edge, range) in bySpan {
            if let free = occupied.firstIndex(where: { lane in !lane.contains { $0.overlaps(range) } }) {
                occupied[free].append(range)
                lanes[edge] = free
            } else {
                lanes[edge] = occupied.count
                occupied.append([range])
            }
        }
        let depth = (ranks.max() ?? 0) + 1
        var exitSlots = [Int](repeating: -1, count: graph.edges.count)
        var entrySlots = exitSlots
        var exitCounts = [Int](repeating: 0, count: depth)
        var entryCounts = exitCounts
        for edge in laneEdges.sorted(by: { (lanes[$0], $0) < (lanes[$1], $1) }) {
            let source = ranks[graph.sources[edge]]
            let target = ranks[graph.targets[edge]]
            exitSlots[edge] = exitCounts[source]
            exitCounts[source] += 1
            entrySlots[edge] = entryCounts[target]
            entryCounts[target] += 1
        }
        self.lanes = lanes
        count = occupied.count
        self.exitSlots = exitSlots
        self.exitCounts = exitCounts
        self.entrySlots = entrySlots
        self.entryCounts = entryCounts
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
}

/// Orthogonal routes for a placed layered graph.
///
/// - A forward edge leaves the bottom center of its source, turns in the middle of each gap between ranks to reach
///   its next waypoint (or its target), and enters its target's top center. Between gaps it runs straight down
///   through its waypoints, which hold a slot of their own in each rank they pass, so it never crosses a node.
/// - An edge drawn against the flow leaves its source's bottom center, runs left to its lane in the gap below the
///   source's rank, up the lane, and right in the gap above the target's rank to the target's top center.
/// - A self-loop runs around the node's right side.
struct EdgeRouter {
    let graph: LayoutGraph
    let layered: LayeredGraph
    let lanes: BackEdgeLanes
    let sharedExitLanes: SharedExitLanes
    let configuration: GraphLayoutConfiguration
    /// Each item's center x, shifted into place.
    let centers: [CGFloat]
    /// Each node's frame, by position.
    let frames: [CGRect]
    let rightmost: CGFloat
    let rowTops: [CGFloat]
    let rowBottoms: [CGFloat]

    func route(_ edge: Int) -> [CGPoint] {
        let source = graph.sources[edge]
        let target = graph.targets[edge]
        if source == target {
            return selfLoop(source)
        }
        if graph.isReversed[edge] {
            return laneRoute(edge, source: frames[source], target: frames[target])
        }
        if let lane = sharedExitLanes.byEdge[edge] {
            return sharedExitRoute(from: source, to: target, lane: lane)
        }
        return forwardRoute(layered.chains[edge])
    }

    private func sharedExitRoute(from source: Int, to target: Int, lane: Int) -> [CGPoint] {
        let x = rightmost + CGFloat(lane + 1) * max(4, configuration.backEdgeLaneSpacing)
        let exitY = rowBottoms[graph.ranks[source]] + configuration.verticalSpacing / 3
        let entryY = rowTops[graph.ranks[target]] - configuration.verticalSpacing / 3
        return [
            CGPoint(x: frames[source].midX, y: frames[source].maxY),
            CGPoint(x: frames[source].midX, y: exitY),
            CGPoint(x: x, y: exitY),
            CGPoint(x: x, y: entryY),
            CGPoint(x: frames[target].midX, y: entryY),
            CGPoint(x: frames[target].midX, y: frames[target].minY)
        ]
    }

    private func forwardRoute(_ chain: [Int]) -> [CGPoint] {
        guard let first = chain.first, let last = chain.last else { return [] }
        var points = [CGPoint(x: centers[first], y: frames[first].maxY)]
        for (above, below) in zip(chain, chain.dropFirst()) {
            let channel = rowBottoms[layered.ranks[above]] + configuration.verticalSpacing / 2
            points.append(CGPoint(x: centers[above], y: channel))
            points.append(CGPoint(x: centers[below], y: channel))
        }
        points.append(CGPoint(x: centers[last], y: frames[last].minY))
        return Self.simplified(points)
    }

    private func laneRoute(_ edge: Int, source: CGRect, target: CGRect) -> [CGPoint] {
        let sourceRank = graph.ranks[graph.sources[edge]]
        let targetRank = graph.ranks[graph.targets[edge]]
        let laneX = configuration.contentInsets
            + CGFloat(lanes.count - 1 - lanes.lanes[edge]) * configuration.backEdgeLaneSpacing
        let half = configuration.verticalSpacing / 2
        let exitStep = half / CGFloat(lanes.exitCounts[sourceRank] + 1)
        let entryRoom = targetRank == 0 ? min(half, configuration.contentInsets) : half
        let entryStep = entryRoom / CGFloat(lanes.entryCounts[targetRank] + 1)
        let exitY = rowBottoms[sourceRank] + exitStep * CGFloat(lanes.exitSlots[edge] + 1)
        let entryY = rowTops[targetRank] - entryStep * CGFloat(lanes.entrySlots[edge] + 1)
        return [
            CGPoint(x: source.midX, y: source.maxY),
            CGPoint(x: source.midX, y: exitY),
            CGPoint(x: laneX, y: exitY),
            CGPoint(x: laneX, y: entryY),
            CGPoint(x: target.midX, y: entryY),
            CGPoint(x: target.midX, y: target.minY)
        ]
    }

    private func selfLoop(_ node: Int) -> [CGPoint] {
        let frame = frames[node]
        let rank = graph.ranks[node]
        let next = layered.layers[rank].dropFirst(layered.slots[node] + 1).first(where: layered.isNode)
        let sideRoom = next.map { (frames[$0].minX - frame.maxX) / 2 } ?? 12
        let reach = max(0, min(12, sideRoom))
        let upper = rank == 0 ? configuration.contentInsets : rowTops[rank] - rowBottoms[rank - 1]
        let lower = rank + 1 < rowTops.count ? rowTops[rank + 1] - rowBottoms[rank] : configuration.contentInsets
        let topY = frame.minY - min(reach, max(0, upper) / 2)
        let bottomY = frame.maxY + min(reach, max(0, lower) / 2)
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
