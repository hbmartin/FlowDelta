#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import Foundation

/// A horizontal stretch of route in the gap between two ranks, shared by edges that may meet there, and the
/// verticals that leave it.
struct ChannelRun {
    /// Which runs sit higher in the gap when nothing else orders them: runs toward a lane or corridor (0), then
    /// forward runs (1), then runs from a lane or corridor (2).
    let tier: Int
    private(set) var low: CGFloat
    private(set) var high: CGFloat
    /// Where verticals leave the run for the rank above.
    private(set) var up: [CGFloat] = []
    /// Where verticals leave the run for the rank below.
    private(set) var down: [CGFloat] = []
    /// The edges drawn along the run, by their index among the routed edges.
    private(set) var edges: [Int] = []

    init(tier: Int, up: [CGFloat], down: [CGFloat], edges: [Int]) {
        self.tier = tier
        low = .greatestFiniteMagnitude
        high = -.greatestFiniteMagnitude
        add(up: up, down: down, edges: edges)
    }

    mutating func add(up newUp: [CGFloat], down newDown: [CGFloat], edges newEdges: [Int]) {
        for x in newUp where !up.contains(x) {
            up.append(x)
        }
        for x in newDown where !down.contains(x) {
            down.append(x)
        }
        for x in newUp + newDown {
            low = min(low, x)
            high = max(high, x)
        }
        edges.append(contentsOf: newEdges)
    }

    /// Whether the two runs come within `clearance` of each other along the gap, so they cannot share a track.
    func isNear(_ other: ChannelRun, clearance: CGFloat) -> Bool {
        low < other.high + clearance && other.low < high + clearance
    }

    /// Whether a vertical leaving this run upward meets one leaving `other` downward, so this run must sit higher.
    func mustSitAbove(_ other: ChannelRun, clearance: CGFloat) -> Bool {
        up.contains { x in other.down.contains { abs($0 - x) < clearance } }
    }

    /// The crossings drawn when this run sits above `other`: the other's upward verticals cross this run, and this
    /// run's downward verticals cross the other.
    func crossings(above other: ChannelRun) -> Int {
        other.up.count { $0 > low && $0 < high } + down.count { $0 > other.low && $0 < other.high }
    }
}

/// The runs of every route in each gap between ranks, and the track each run takes.
///
/// The routed edges are the control edges, then the data dependencies (see `DataDependencies`). A route bends only
/// in the gaps. A forward edge has a run in each gap where its next item is not straight below, an edge in a lane
/// has one in the gap below its source and one in the gap above its target, and an edge in a shared corridor
/// likewise; a data dependency between adjacent ranks has one in the gap between. Runs share a track only when
/// they cannot be confused: the control edges leaving one node share a run, as do those entering one node and those
/// entering one corridor, the data dependencies likewise among themselves, and runs far enough apart along the gap
/// share a track. Self-loops stay beside their node and take no run, nor do dependencies side by side in a rank.
///
/// Within a gap the runs are ordered top to bottom (see `ChannelTracks`), so routes that do not share a source or a
/// target never run along each other, and none turns on another's line; nor does a data dependency on a control
/// edge's, whatever their ends.
struct RouteChannels {
    /// A run's position: its gap, counted from the margin above the first rank, and its index in that gap.
    struct Place: Hashable {
        let gap: Int
        let run: Int
    }

    /// How near two verticals or two runs may come before they read as touching.
    static let clearance: CGFloat = 8

    /// The runs in each gap. The gap below rank `r` is at `r + 1`, so `0` is the margin above the first rank.
    let runs: [[ChannelRun]]
    /// Each routed edge's runs in route order; nil where a route passes a gap straight.
    let places: [[Place?]]
    /// Each run's track, counted from the top of its gap, and its dogleg if it has one.
    let tracks: [[TrackAssignment]]

    init(
        graph: LayoutGraph,
        layered: LayeredGraph,
        centers: [CGFloat],
        laneX: (Int) -> CGFloat,
        corridorX: (Int) -> CGFloat?,
        data: DataRoutes
    ) {
        var builder = Builder(gapCount: (graph.ranks.max() ?? 0) + 2, fanOut: Self.fanOut(layered, centers: centers))
        let dependencies = data.dependencies
        var places = [[Place?]](repeating: [], count: graph.edges.count + dependencies.count)
        for edge in graph.edges.indices where graph.sources[edge] != graph.targets[edge] {
            let source = graph.sources[edge]
            let target = graph.targets[edge]
            if graph.isReversed[edge] {
                places[edge] = builder.lane(
                    edge,
                    ranks: (graph.ranks[source], graph.ranks[target]),
                    ends: (centers[source], centers[target]),
                    laneX: laneX(edge),
                    keys: (.own(edge, 0), .own(edge, 1))
                )
            } else if let corridor = corridorX(edge) {
                places[edge] = builder.corridor(edge, graph: graph, centers: centers, corridorX: corridor)
            } else {
                places[edge] = builder.forward(edge, graph: graph, layered: layered, centers: centers)
            }
        }
        let offset = graph.edges.count
        for dependency in dependencies.ids.indices where dependencies.shapes[dependency] != .beside {
            let source = dependencies.sources[dependency]
            let target = dependencies.targets[dependency]
            let rising = graph.ranks[target] <= graph.ranks[source]
            places[offset + dependency] = builder.dependency(
                offset + dependency,
                ranks: (graph.ranks[source], graph.ranks[target]),
                ends: (data.exitX[dependency], data.entryX[dependency]),
                laneX: data.laneX[dependency],
                keys: (.dataFrom(source, rising: rising), .dataInto(target, rising: rising))
            )
        }
        runs = builder.runs
        self.places = places
        let sources = graph.sources + dependencies.sources
        let targets = graph.targets + dependencies.targets
        tracks = zip(builder.runs, builder.columns).map { gap, columns in
            ChannelTracks.assign(gap, columns: columns, clearance: Self.clearance) { first, second in
                first.contains { edge in
                    second.contains {
                        ($0 >= offset) != (edge >= offset)
                            || (sources[$0] != sources[edge] && targets[$0] != targets[edge])
                    }
                }
            }
        }
    }

    /// How many tracks each gap holds.
    var trackCounts: [Int] {
        tracks.map { gap in gap.map { max($0.track, $0.dogleg?.track ?? 0) + 1 }.max() ?? 0 }
    }

    /// The x of each item along a forward chain's route: a step narrower than a rounding error is drawn straight.
    static func columns(of chain: [Int], centers: [CGFloat]) -> [CGFloat] {
        var columns: [CGFloat] = []
        columns.reserveCapacity(chain.count)
        for item in chain {
            let x = centers[item]
            columns.append(columns.last.map { snapped(x, to: $0) } ?? x)
        }
        return columns
    }

    /// Aligns almost coincident ports before both track assignment and route drawing.
    static func snapped(_ x: CGFloat, to other: CGFloat) -> CGFloat {
        abs(x - other) < 0.01 ? other : x
    }

    /// How many forward edges leave each node with a bend in the gap below it.
    private static func fanOut(_ layered: LayeredGraph, centers: [CGFloat]) -> [Int] {
        var counts = [Int](repeating: 0, count: layered.nodeCount)
        for chain in layered.chains where chain.count > 1 {
            let start = Self.columns(of: Array(chain.prefix(2)), centers: centers)
            if start[0] != start[1] {
                counts[chain[0]] += 1
            }
        }
        return counts
    }
}

/// Collects the runs gap by gap, merging the pieces that share a run.
private struct Builder {
    enum Key: Hashable {
        case from(Int)
        case into(Int)
        case corridor(Int, entering: Bool)
        case own(Int, Int)
        /// A rising route occupies a different side of the track from a descending route.
        case dataFrom(Int, rising: Bool)
        case dataInto(Int, rising: Bool)
    }

    private(set) var runs: [[ChannelRun]]
    /// Where verticals pass each gap without a run: straight forward edges, lanes and corridors.
    private(set) var columns: [[CGFloat]]
    private var keys: [[Key: Int]]
    private let fanOut: [Int]

    init(gapCount: Int, fanOut: [Int]) {
        runs = [[ChannelRun]](repeating: [], count: gapCount)
        columns = [[CGFloat]](repeating: [], count: gapCount)
        keys = [[Key: Int]](repeating: [:], count: gapCount)
        self.fanOut = fanOut
    }

    /// A lane edge's run below its source and run above its target, under `keys`, or one run when both are the
    /// same gap. `ranks` are its source's and target's, and `ends` where it leaves the one and enters the other.
    mutating func lane(
        _ edge: Int,
        ranks: (source: Int, target: Int),
        ends: (exit: CGFloat, entry: CGFloat),
        laneX: CGFloat,
        keys: (exit: Key, entry: Key)
    ) -> [RouteChannels.Place?] {
        let exitRank = ranks.source
        let entryRank = ranks.target - 1
        guard exitRank != entryRank else {
            return [place(exitRank, keys.exit, tier: 1, up: [ends.exit], down: [ends.entry], edge: edge)]
        }
        let rising = entryRank < exitRank
        pass(laneX, between: exitRank, and: entryRank)
        return [
            place(
                exitRank,
                keys.exit,
                tier: 0,
                up: rising ? [ends.exit, laneX] : [ends.exit],
                down: rising ? [] : [laneX],
                edge: edge
            ),
            place(
                entryRank,
                keys.entry,
                tier: 2,
                up: rising ? [] : [laneX],
                down: rising ? [laneX, ends.entry] : [ends.entry],
                edge: edge
            )
        ]
    }

    /// A data dependency's runs: through its lane if it has one, else across the gap below its source, or straight
    /// down when its ends line up.
    mutating func dependency(
        _ edge: Int,
        ranks: (source: Int, target: Int),
        ends: (exit: CGFloat, entry: CGFloat),
        laneX: CGFloat?,
        keys: (exit: Key, entry: Key)
    ) -> [RouteChannels.Place?] {
        if let laneX {
            return lane(edge, ranks: ranks, ends: ends, laneX: laneX, keys: keys)
        }
        guard ends.exit != ends.entry else {
            columns[ranks.source + 1].append(ends.exit)
            return [nil]
        }
        return [place(ranks.source, keys.exit, tier: 1, up: [ends.exit], down: [ends.entry], edge: edge)]
    }

    /// A corridor edge's run to its corridor and run from it; edges into one corridor share them.
    mutating func corridor(
        _ edge: Int,
        graph: LayoutGraph,
        centers: [CGFloat],
        corridorX: CGFloat
    ) -> [RouteChannels.Place?] {
        let source = graph.sources[edge]
        let target = graph.targets[edge]
        pass(corridorX, between: graph.ranks[source], and: graph.ranks[target] - 1)
        return [
            place(
                graph.ranks[source],
                .corridor(target, entering: false),
                tier: 0,
                up: [centers[source]],
                down: [corridorX],
                edge: edge
            ),
            place(
                graph.ranks[target] - 1,
                .corridor(target, entering: true),
                tier: 2,
                up: [corridorX],
                down: [centers[target]],
                edge: edge
            )
        ]
    }

    /// A forward edge's run in each gap where it bends. The edges leaving a node share a run when several bend
    /// there; otherwise the edges entering a node do.
    mutating func forward(
        _ edge: Int,
        graph: LayoutGraph,
        layered: LayeredGraph,
        centers: [CGFloat]
    ) -> [RouteChannels.Place?] {
        let chain = layered.chains[edge]
        let routeX = RouteChannels.columns(of: chain, centers: centers)
        let source = graph.sources[edge]
        let target = graph.targets[edge]
        var places: [RouteChannels.Place?] = []
        for step in chain.indices.dropLast() {
            guard routeX[step] != routeX[step + 1] else {
                columns[layered.ranks[chain[step]] + 1].append(routeX[step])
                places.append(nil)
                continue
            }
            let key: Key = if step == 0, fanOut[source] > 1 {
                .from(source)
            } else if step == chain.count - 2 {
                .into(target)
            } else {
                .own(edge, step)
            }
            let rank = layered.ranks[chain[step]]
            places.append(place(rank, key, tier: 1, up: [routeX[step]], down: [routeX[step + 1]], edge: edge))
        }
        return places
    }

    /// Records a vertical at `x` through the gaps strictly between the gaps below two ranks.
    private mutating func pass(_ x: CGFloat, between first: Int, and second: Int) {
        for rankAbove in stride(from: min(first, second) + 1, to: max(first, second), by: 1) {
            columns[rankAbove + 1].append(x)
        }
    }

    private mutating func place(
        _ rankAbove: Int,
        _ key: Key,
        tier: Int,
        up: [CGFloat],
        down: [CGFloat],
        edge: Int
    ) -> RouteChannels.Place {
        let gap = rankAbove + 1
        if let run = keys[gap][key] {
            runs[gap][run].add(up: up, down: down, edges: [edge])
            return RouteChannels.Place(gap: gap, run: run)
        }
        keys[gap][key] = runs[gap].count
        runs[gap].append(ChannelRun(tier: tier, up: up, down: down, edges: [edge]))
        return RouteChannels.Place(gap: gap, run: runs[gap].count - 1)
    }
}
