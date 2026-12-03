#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import Foundation

/// The ranks of a prepared graph as ordered layers of items: the nodes, then one waypoint for every rank that a
/// forward edge passes without stopping. Edges drawn against the flow have no items; they route in lanes.
///
/// Layers start in seed order: nodes by source order and ID, with each waypoint after its edge's source, ordered by
/// the edge's target and position. When the layers respect anchors, anchored nodes come first, by their anchor's x,
/// and keep that order through every sweep. Median sweeps then reorder the layers.
struct LayeredGraph {
    /// A total order for the initial layers.
    struct Seed: Comparable {
        let primary: Int
        let secondary: Int
        let tertiary: Int

        static func < (lhs: Seed, rhs: Seed) -> Bool {
            (lhs.primary, lhs.secondary, lhs.tertiary) < (rhs.primary, rhs.secondary, rhs.tertiary)
        }
    }

    /// Items below this are the graph's nodes, at their positions; the rest are waypoints.
    let nodeCount: Int
    private(set) var ranks: [Int]
    private(set) var widths: [CGFloat]
    private(set) var isAnchored: [Bool]
    private(set) var seeds: [Seed]
    /// Each item's neighbors one rank up, through forward edges and their waypoints.
    private(set) var upper: [[Int]]
    /// Each item's neighbors one rank down.
    private(set) var lower: [[Int]]
    /// Each control edge's items from its source to its target, or empty when it is drawn against the flow.
    private(set) var chains: [[Int]] = []
    private(set) var layers: [[Int]]
    /// Each item's index in its layer.
    private(set) var slots: [Int]

    init(_ graph: LayoutGraph, respectingAnchors: Bool, sharedExitLanes: [Int: Int] = [:]) {
        nodeCount = graph.nodeCount
        ranks = graph.ranks
        widths = graph.sizes.map(\.width)
        let anchorX = respectingAnchors ? graph.anchorX : [CGFloat?](repeating: nil, count: nodeCount)
        isAnchored = anchorX.map { $0 != nil }
        let order = (0 ..< nodeCount).sorted { lhs, rhs in
            let left = anchorX[lhs]
            let right = anchorX[rhs]
            return (left == nil ? 1 : 0, left ?? 0, lhs) < (right == nil ? 1 : 0, right ?? 0, rhs)
        }
        var nodeSeeds = [Int](repeating: 0, count: nodeCount)
        for (seed, node) in order.enumerated() {
            nodeSeeds[node] = seed
        }
        seeds = nodeSeeds.map { Seed(primary: $0, secondary: -1, tertiary: -1) }
        upper = [[Int]](repeating: [], count: nodeCount)
        lower = [[Int]](repeating: [], count: nodeCount)
        layers = []
        slots = []
        for edge in graph.edges.indices {
            guard !graph.isReversed[edge], sharedExitLanes[edge] == nil else {
                chains.append([])
                continue
            }
            let source = graph.sources[edge]
            let target = graph.targets[edge]
            var chain = [source]
            for rank in stride(from: ranks[source] + 1, to: ranks[target], by: 1) {
                chain.append(ranks.count)
                ranks.append(rank)
                widths.append(0)
                isAnchored.append(false)
                seeds.append(Seed(primary: nodeSeeds[source], secondary: nodeSeeds[target], tertiary: edge))
                upper.append([])
                lower.append([])
            }
            chain.append(target)
            for (above, below) in zip(chain, chain.dropFirst()) {
                lower[above].append(below)
                upper[below].append(above)
            }
            chains.append(chain)
        }
        layers = [[Int]](repeating: [], count: (ranks.max() ?? -1) + 1)
        for item in ranks.indices {
            layers[ranks[item]].append(item)
        }
        let seeds = seeds
        for layer in layers.indices {
            layers[layer].sort { seeds[$0] < seeds[$1] }
        }
        slots = [Int](repeating: 0, count: ranks.count)
        updateSlots()
    }

    var itemCount: Int {
        ranks.count
    }

    func isNode(_ item: Int) -> Bool {
        item < nodeCount
    }

    /// Whether every layer already lists its anchored nodes in the left-to-right order of their anchors.
    func agrees(withAnchors anchorX: [CGFloat?]) -> Bool {
        layers.allSatisfy { layer in
            var previous = -CGFloat.greatestFiniteMagnitude
            for item in layer where isNode(item) {
                guard let anchor = anchorX[item] else { continue }
                if anchor < previous {
                    return false
                }
                previous = anchor
            }
            return true
        }
    }

    // MARK: Crossing reduction

    /// Reorders the layers by median sweeps, alternately down (each layer by its upper neighbors) and up, for up to
    /// `rounds` rounds, and keeps the order with the fewest crossings seen, the seed order included. Anchored nodes
    /// keep their anchors' left-to-right order in every layer.
    mutating func reduceCrossings(rounds: Int) {
        var best = layers
        var fewest = crossingCount()
        var round = 0
        while fewest > 0, round < rounds, layers.count > 1 {
            for layer in 1 ..< layers.count {
                reorder(layer, by: upper)
            }
            keepIfFewer(&best, &fewest)
            for layer in (0 ..< layers.count - 1).reversed() {
                reorder(layer, by: lower)
            }
            keepIfFewer(&best, &fewest)
            round += 1
        }
        layers = best
        updateSlots()
    }

    /// The crossings between every pair of adjacent layers: for each layer, the edges to the next layer are visited
    /// left to right, and each counts the edges already visited that end further right.
    func crossingCount() -> Int {
        var total = 0
        var targets: [Int] = []
        var tree: [Int] = []
        for layer in layers.indices.dropLast() {
            let bound = layers[layer + 1].count
            tree.removeAll(keepingCapacity: true)
            tree.append(contentsOf: repeatElement(0, count: bound + 1))
            var visited = 0
            for item in layers[layer] {
                targets.removeAll(keepingCapacity: true)
                for neighbor in lower[item] {
                    targets.append(slots[neighbor])
                }
                // An item's own edges never cross each other, so count them all before recording any.
                for target in targets {
                    total += visited - Self.prefixCount(tree, through: target)
                }
                for target in targets {
                    Self.record(&tree, target)
                    visited += 1
                }
            }
        }
        return total
    }

    private mutating func keepIfFewer(_ best: inout [[Int]], _ fewest: inout Int) {
        let count = crossingCount()
        if count < fewest {
            fewest = count
            best = layers
        }
    }

    /// Sorts one layer by the median slot of each item's neighbors in the adjacent layer. An item without neighbors
    /// there keeps its slot as its key; ties keep the current order.
    private mutating func reorder(_ layer: Int, by neighbors: [[Int]]) {
        let items = layers[layer]
        var keyed: [(key: CGFloat, slot: Int)] = []
        keyed.reserveCapacity(items.count)
        for (slot, item) in items.enumerated() {
            keyed.append((medianSlot(of: neighbors[item]) ?? CGFloat(slot), slot))
        }
        keyed.sort { ($0.key, $0.slot) < ($1.key, $1.slot) }
        var reordered = keyed.map { items[$0.slot] }
        let anchoredSlots = reordered.indices.filter { isAnchored[reordered[$0]] }
        if anchoredSlots.count > 1 {
            let anchored = anchoredSlots.map { reordered[$0] }.sorted { seeds[$0] < seeds[$1] }
            for (slot, item) in zip(anchoredSlots, anchored) {
                reordered[slot] = item
            }
        }
        layers[layer] = reordered
        for (slot, item) in reordered.enumerated() {
            slots[item] = slot
        }
    }

    private func medianSlot(of items: [Int]) -> CGFloat? {
        switch items.count {
        case 0:
            nil
        case 1:
            CGFloat(slots[items[0]])
        case 2:
            CGFloat(slots[items[0]] + slots[items[1]]) / 2
        default:
            Self.median(items.map { CGFloat(slots[$0]) })
        }
    }

    private mutating func updateSlots() {
        for layer in layers {
            for (slot, item) in layer.enumerated() {
                slots[item] = slot
            }
        }
    }

    /// The median of `values`, or the mean of the middle two for an even count; nil when there are none.
    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// How many recorded values are at most `value`, in a Fenwick tree over `0 ..< tree.count - 1`.
    private static func prefixCount(_ tree: [Int], through value: Int) -> Int {
        var index = value + 1
        var count = 0
        while index > 0 {
            count += tree[index]
            index -= index & -index
        }
        return count
    }

    private static func record(_ tree: inout [Int], _ value: Int) {
        var index = value + 1
        while index < tree.count {
            tree[index] += 1
            index += index & -index
        }
    }
}
