#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import Foundation

/// The side of the nodes a lane runs on.
enum LaneSide {
    case left
    case right
}

/// An edge drawn through a lane beside the nodes: a control edge drawn against the flow, other than a self-loop,
/// or a data dependency whose ends are not in adjacent ranks. It turns once in the gap below its source's rank and
/// once in the gap above its target's.
struct LaneRequest {
    /// The edge's index among the routed edges: the control edges, then the data dependencies.
    let edge: Int
    let source: Int
    let target: Int
    let sourceRank: Int
    let targetRank: Int
    /// Where the route leaves its source and enters its target.
    let ends: (exit: CGFloat, entry: CGFloat)

    var ranks: ClosedRange<Int> {
        min(sourceRank, targetRank) ... max(sourceRank, targetRank)
    }
}

/// The verticals a control lane's turns would cross on each side: in each gap, the forward routes between the ranks
/// either side of it, and on the right the corridors beyond the nodes.
///
/// A forward vertical counts for each of its ends that lies outward of the lane's source (in the gap below it) or
/// target (in the gap above it): 2 when the lane's turn must cross it, 1 when the tracks may order them clear. An
/// end in the source's or target's own rank is compared by its slot there, an end at a node by the node's center,
/// and an end at a waypoint of another rank is taken to lie straight on from the other end. A corridor counts 2
/// where it spans the gap and 1 where it ends there. The count depends only on the layer order and the node
/// centers, so laying a graph out again with its own centers as anchors, which may move waypoints, puts every
/// lane on the same side.
struct LaneCrossings {
    /// Each gap's forward verticals, by the items at their top and bottom ends.
    private let pieces: [[(top: Int, bottom: Int)]]
    private let slots: [Int]
    /// Each item's center x, used for nodes only.
    private let centers: [CGFloat]
    private let isNode: [Bool]
    /// How much each gap's corridors weigh.
    private let corridors: [Int]

    init(_ graph: LayoutGraph, layered: LayeredGraph, centers: [CGFloat], corridors: SharedExitLanes) {
        let gapCount = (graph.ranks.max() ?? 0) + 2
        var pieces = [[(top: Int, bottom: Int)]](repeating: [], count: gapCount)
        for chain in layered.chains where chain.count > 1 && chain[0] != chain[chain.count - 1] {
            for (above, below) in zip(chain, chain.dropFirst()) {
                pieces[layered.ranks[above] + 1].append((above, below))
            }
        }
        self.pieces = pieces
        slots = layered.slots
        self.centers = centers
        isNode = (0 ..< layered.itemCount).map(layered.isNode)
        // Each corridor runs from the gap below its highest source's rank to the gap above its terminal.
        var spans: [ClosedRange<Int>?] = []
        for edge in corridors.byEdge.keys.sorted() {
            guard let lane = corridors.byEdge[edge] else { continue }
            let gaps = graph.ranks[graph.sources[edge]] + 1 ... graph.ranks[graph.targets[edge]]
            while spans.count <= lane {
                spans.append(nil)
            }
            spans[lane] = spans[lane].map { min($0.lowerBound, gaps.lowerBound) ... gaps.upperBound } ?? gaps
        }
        var weights = [Int](repeating: 0, count: gapCount)
        for case let gaps? in spans {
            for gap in gaps {
                weights[gap] += gaps.count > 1 && gap != gaps.lowerBound && gap != gaps.upperBound ? 2 : 1
            }
        }
        self.corridors = weights
    }

    /// How many verticals a request's turns would cross on a side.
    func cost(of request: LaneRequest, on side: LaneSide) -> Int {
        let exitGap = request.sourceRank + 1
        let entryGap = request.targetRank
        var total = side == .left ? 0 : corridors[exitGap] + corridors[entryGap]
        for piece in pieces[exitGap] where piece.top != request.source {
            total += weight(near: piece.top, far: piece.bottom, outwardOf: request.source, on: side)
        }
        for piece in pieces[entryGap] where piece.bottom != request.target {
            total += weight(near: piece.bottom, far: piece.top, outwardOf: request.target, on: side)
        }
        return total
    }

    /// How many ends of a vertical lie outward of `node` on a side: `near` is the end in the node's rank. A node
    /// within a rounding error of the node's center is not outward of it.
    private func weight(near: Int, far: Int, outwardOf node: Int, on side: LaneSide) -> Int {
        let sign = side == .left ? -1 : 1
        let nearOut = (slots[near] - slots[node]) * sign > 0
        let farOut = isNode[far] ? (centers[far] - centers[node]) * CGFloat(sign) > 0.01 : nearOut
        return (nearOut ? 1 : 0) + (farOut ? 1 : 0)
    }
}

/// Lanes beside the nodes, for the control edges drawn against the flow and the data dependencies between ranks
/// that are not adjacent.
///
/// **Side.** A control lane goes on the side where its turns cross fewer verticals (see `LaneCrossings`), and stays
/// on the left on a tie. Data lanes always run on the right, so data dependencies never move a node sideways.
///
/// **Nesting.** Control lanes run nearest the nodes, `backEdgeLaneSpacing` apart; on the right they run outside the
/// corridors, and the data lanes outside them, `dataLaneSpacing` apart. Within each, lanes go in order of the ranks
/// they span, shortest first, and each takes the lane nearest the nodes that no lane with an overlapping rank range
/// holds. An inner loop's lane therefore runs nearer the nodes than the loop around it, and lanes whose ranks do
/// not overlap share one. Lanes that span as many ranks go in order of their source's x, then their target's,
/// nearest the side first: of two edges that leave one rank for one rank, the one whose source is nearer the side
/// takes the inner lane, so the other's drop to its lane does not cross the first's run.
struct SideLanes {
    /// Each routed edge's side, or nil when it has no lane.
    let sides: [LaneSide?]
    /// Each routed edge's lane among the lanes of its kind on its side, counted outward from the nodes, or -1.
    let slots: [Int]
    /// Whether each routed edge's lane is a data lane.
    private let isData: [Bool]
    /// How many control lanes run on the left.
    let leftCount: Int
    /// How many control lanes run on the right, inside the data lanes.
    let rightCount: Int

    init(control: [LaneRequest], data: [LaneRequest], edgeCount: Int, crossings: LaneCrossings) {
        var sides = [LaneSide?](repeating: nil, count: edgeCount)
        var slots = [Int](repeating: -1, count: edgeCount)
        var isData = [Bool](repeating: false, count: edgeCount)
        for request in control {
            let left = crossings.cost(of: request, on: .left)
            let right = crossings.cost(of: request, on: .right)
            sides[request.edge] = left <= right ? .left : .right
        }
        for request in data {
            sides[request.edge] = .right
            isData[request.edge] = true
        }
        leftCount = Self.nest(control.filter { sides[$0.edge] == .left }, on: .left, into: &slots)
        rightCount = Self.nest(control.filter { sides[$0.edge] == .right }, on: .right, into: &slots)
        _ = Self.nest(data, on: .right, into: &slots)
        self.sides = sides
        self.slots = slots
        self.isData = isData
    }

    /// The distance between data lanes.
    static func dataLaneSpacing(_ configuration: GraphLayoutConfiguration) -> CGFloat {
        max(DominatorAnchoredLayout.minimumTrackSpacing, configuration.backEdgeLaneSpacing / 2)
    }

    /// The room the left lanes take between the content inset and the nodes.
    func leftWidth(_ configuration: GraphLayoutConfiguration) -> CGFloat {
        CGFloat(leftCount) * configuration.backEdgeLaneSpacing
    }

    /// The x of an edge's lane, given where the nodes start on the left and where the right lanes start counting.
    func x(of edge: Int, nodesLeft: CGFloat, rightBase: CGFloat, configuration: GraphLayoutConfiguration) -> CGFloat? {
        guard let side = sides[edge] else { return nil }
        let spacing = configuration.backEdgeLaneSpacing
        let slot = CGFloat(slots[edge])
        if isData[edge] {
            return rightBase + CGFloat(rightCount + 1) * spacing + slot * Self.dataLaneSpacing(configuration)
        }
        return side == .left ? nodesLeft - (slot + 1) * spacing : rightBase + (slot + 1) * spacing
    }

    /// Gives each request a lane on its side and returns how many lanes they take.
    private static func nest(_ requests: [LaneRequest], on side: LaneSide, into slots: inout [Int]) -> Int {
        let sign: CGFloat = side == .left ? 1 : -1
        let ordered = requests.sorted { first, second in
            (first.ranks.count, sign * first.ends.exit, sign * first.ends.entry, first.edge)
                < (second.ranks.count, sign * second.ends.exit, sign * second.ends.entry, second.edge)
        }
        var occupied: [[ClosedRange<Int>]] = []
        for request in ordered {
            if let free = occupied.firstIndex(where: { lane in !lane.contains { $0.overlaps(request.ranks) } }) {
                occupied[free].append(request.ranks)
                slots[request.edge] = free
            } else {
                slots[request.edge] = occupied.count
                occupied.append([request.ranks])
            }
        }
        return occupied.count
    }
}
