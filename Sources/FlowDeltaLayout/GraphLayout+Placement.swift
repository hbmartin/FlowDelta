#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import Foundation

/// Horizontal placement of a layered graph's items.
///
/// Items start packed left to right in each layer. Five passes then alternate down and up the layers, ending on the
/// way down, so a long edge's waypoints follow its source and run straight rather than stepping toward a far target
/// at every rank. Each pass works in two steps per layer:
///
/// 1. **Median of placed neighbors.** Each item asks for the median center of its neighbors in the layer just
///    placed (above on the way down, below on the way up), counting only nodes when a node has any node neighbors,
///    so a node lines up with the statement before or after it rather than with a passing waypoint. An anchored node
///    asks for its anchor; an item without such neighbors keeps its center.
/// 2. **Compaction.** A left-to-right pool-adjacent-violators pass finds the centers closest to those requests (in
///    least squares) that keep the layer's order and spacing. Items that would overlap merge into a block placed at
///    the mean request of its most important members: anchored nodes, then nodes, then waypoints. Two branches that
///    both ask for their decision's center end up either side of it, while a waypoint gives way to a node.
///
/// Nodes are `nodeSpacing` apart; a waypoint is `edgeSpacing` from its neighbors. The result is not yet shifted to
/// the content inset.
extension LayeredGraph {
    static let placementPasses = 5

    func horizontalCenters(nodeSpacing: CGFloat, edgeSpacing: CGFloat, anchorX: [CGFloat?]) -> [CGFloat] {
        var centers = [CGFloat](repeating: 0, count: itemCount)
        for layer in layers {
            var left: CGFloat = 0
            for (slot, item) in layer.enumerated() {
                centers[item] = left + widths[item] / 2
                if slot + 1 < layer.count {
                    left += widths[item] + gap(
                        item,
                        layer[slot + 1],
                        nodeSpacing: nodeSpacing,
                        edgeSpacing: edgeSpacing
                    )
                }
            }
        }
        for pass in 0 ..< Self.placementPasses {
            let downward = pass.isMultiple(of: 2)
            let order = downward ? Array(layers.indices) : Array(layers.indices.reversed())
            for layer in order {
                align(
                    layers[layer],
                    to: downward ? upper : lower,
                    centers: &centers,
                    spacing: (nodeSpacing, edgeSpacing),
                    anchorX: anchorX
                )
            }
        }
        return centers
    }

    private func align(
        _ items: [Int],
        to neighbors: [[Int]],
        centers: inout [CGFloat],
        spacing: (node: CGFloat, edge: CGFloat),
        anchorX: [CGFloat?]
    ) {
        var requests: [PlacementRequest] = []
        requests.reserveCapacity(items.count)
        for (slot, item) in items.enumerated() {
            let distance = slot + 1 < items.count
                ? widths[item] / 2 + gap(item, items[slot + 1], nodeSpacing: spacing.node, edgeSpacing: spacing.edge)
                + widths[items[slot + 1]] / 2
                : 0
            if isNode(item), let anchor = anchorX[item] {
                requests.append(PlacementRequest(center: anchor, priority: 2, distanceToNext: distance))
            } else {
                requests.append(PlacementRequest(
                    center: preferredCenter(of: item, neighbors: neighbors, centers: centers) ?? centers[item],
                    priority: isNode(item) ? 1 : 0,
                    distanceToNext: distance
                ))
            }
        }
        for (item, center) in zip(items, Self.compact(requests)) {
            centers[item] = center
        }
    }

    private func preferredCenter(of item: Int, neighbors: [[Int]], centers: [CGFloat]) -> CGFloat? {
        let all = neighbors[item]
        guard all.count > 1 else { return all.first.map { centers[$0] } }
        var values: [CGFloat] = []
        if isNode(item) {
            for neighbor in all where isNode(neighbor) {
                values.append(centers[neighbor])
            }
        }
        if values.isEmpty {
            values = all.map { centers[$0] }
        }
        return Self.median(values)
    }

    private func gap(_ left: Int, _ right: Int, nodeSpacing: CGFloat, edgeSpacing: CGFloat) -> CGFloat {
        isNode(left) && isNode(right) ? nodeSpacing : edgeSpacing
    }

    /// The centers closest to the requested ones, in least squares by priority tier, that keep each item at least
    /// `distanceToNext` left of the next.
    static func compact(_ requests: [PlacementRequest]) -> [CGFloat] {
        var offsets = [CGFloat](repeating: 0, count: requests.count)
        for index in requests.indices.dropFirst() {
            offsets[index] = offsets[index - 1] + requests[index - 1].distanceToNext
        }
        var blocks: [PlacementBlock] = []
        for (index, request) in requests.enumerated() {
            var block = PlacementBlock(index: index, value: request.center - offsets[index], priority: request.priority)
            while let previous = blocks.last, previous.value > block.value {
                blocks.removeLast()
                block = previous.merged(with: block)
            }
            blocks.append(block)
        }
        var centers = [CGFloat](repeating: 0, count: requests.count)
        for block in blocks {
            let value = block.value
            for index in block.start ... block.end {
                centers[index] = value + offsets[index]
            }
        }
        return centers
    }
}

/// One item's requested center in a layer, how much it counts, and the least distance to the next item's center.
struct PlacementRequest {
    let center: CGFloat
    /// 2 for an anchored node, 1 for a node, 0 for a waypoint.
    let priority: Int
    let distanceToNext: CGFloat
}

/// A run of items that touch, placed at the mean request of its highest-priority members.
struct PlacementBlock {
    private(set) var start: Int
    private(set) var end: Int
    private var priority: Int
    private var sum: CGFloat
    private var count: CGFloat

    init(index: Int, value: CGFloat, priority: Int) {
        start = index
        end = index
        self.priority = priority
        sum = value
        count = 1
    }

    var value: CGFloat {
        sum / count
    }

    func merged(with next: PlacementBlock) -> PlacementBlock {
        var merged = self
        merged.end = next.end
        if next.priority > priority {
            merged.priority = next.priority
            merged.sum = next.sum
            merged.count = next.count
        } else if next.priority == priority {
            merged.sum += next.sum
            merged.count += next.count
        }
        return merged
    }
}
