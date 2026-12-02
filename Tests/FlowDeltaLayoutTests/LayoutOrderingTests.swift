#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
@testable import FlowDeltaLayout
import Foundation
import XCTest

final class LayoutOrderingTests: XCTestCase {
    func testMedianSweepsNeverAddCrossingsToTheSeedOrder() {
        var generator = SplitMix64(seed: 0x5357_4545)
        var improved = 0
        for round in 0 ..< 80 {
            let count = 4 + generator.next(below: 40)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: 2 * count),
                using: &generator
            )
            var layered = LayeredGraph(prepared(graph), respectingAnchors: false)
            let seeded = layered.crossingCount()
            XCTAssertEqual(seeded, Self.bruteForceCrossings(layered), "round \(round)")
            layered.reduceCrossings(rounds: DominatorAnchoredLayout.crossingReductionRounds)
            let reduced = layered.crossingCount()

            XCTAssertEqual(reduced, Self.bruteForceCrossings(layered), "round \(round)")
            XCTAssertLessThanOrEqual(reduced, seeded, "round \(round)")
            improved += reduced < seeded ? 1 : 0
        }
        XCTAssertGreaterThan(improved, 40, "The sweeps remove crossings on most random graphs")
    }

    func testAnchoredNodesKeepTheirAnchorsOrderThroughTheSweeps() {
        var generator = SplitMix64(seed: 0x414E_434F)
        for round in 0 ..< 40 {
            let count = 4 + generator.next(below: 30)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: 2 * count),
                using: &generator
            )
            var anchors: [StableID: CGPoint] = [:]
            for node in graph.nodes where generator.next(below: 2) == 0 {
                anchors[node.id] = CGPoint(x: CGFloat(generator.next(below: 2000)), y: 0)
            }
            let prepared = prepared(graph, anchors: anchors)
            var layered = LayeredGraph(prepared, respectingAnchors: true)
            layered.reduceCrossings(rounds: DominatorAnchoredLayout.crossingReductionRounds)

            XCTAssertTrue(layered.agrees(withAnchors: prepared.anchorX), "round \(round)")
        }
    }

    func testWaypointsFillEveryRankALongEdgeSkips() throws {
        let graph = LayoutFixture.graph(
            ["entry", "a", "b", "c", "exit"],
            [
                ("entry", "a", .fallthrough), ("a", "b", .fallthrough), ("b", "c", .fallthrough),
                ("c", "exit", .fallthrough), ("entry", "exit", .returnFlow)
            ]
        )
        let prepared = prepared(graph)
        let layered = LayeredGraph(prepared, respectingAnchors: false)
        let edge = try XCTUnwrap(prepared.edges.firstIndex { $0.kind == .returnFlow })
        let chain = layered.chains[edge]

        XCTAssertEqual(chain.map { layered.ranks[$0] }, [0, 1, 2, 3, 4])
        XCTAssertEqual(chain.dropFirst().dropLast().filter(layered.isNode), [])
        XCTAssertEqual(layered.itemCount, graph.nodes.count + 3)
    }

    private func prepared(_ graph: ControlFlowGraph, anchors: [StableID: CGPoint] = [:]) -> LayoutGraph {
        LayoutGraph(graph, nodeSizes: [:], defaultSize: CGSize(width: 180, height: 64), anchors: anchors)
    }

    /// Every pair of edges between adjacent layers whose ends are in opposite orders.
    private static func bruteForceCrossings(_ layered: LayeredGraph) -> Int {
        var total = 0
        for layer in layered.layers.dropLast() {
            let edges = layer.flatMap { item in
                layered.lower[item].map { (layered.slots[item], layered.slots[$0]) }
            }
            for (offset, first) in edges.enumerated() {
                for second in edges.dropFirst(offset + 1)
                    where (first.0 - second.0) * (first.1 - second.1) < 0
                {
                    total += 1
                }
            }
        }
        return total
    }
}
