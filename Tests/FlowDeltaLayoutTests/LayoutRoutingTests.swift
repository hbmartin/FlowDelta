#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import FlowDeltaLayout
import Foundation
import XCTest

final class LayoutRoutingTests: XCTestCase {
    func testShippingTargetGraphKeepsEveryRouteInvariant() {
        let (graph, sizes) = LayoutFixture.shippingTarget()
        let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)

        RouteInvariants.assertHold(graph, result)
    }

    func testEarlyReturnRunsInAColumnOfItsOwn() throws {
        // The return's waypoints used to step left under `if priority`, so its route touched the corner where
        // `after for` turns into `if priority` and then ran on along the false branch's horizontal.
        let (graph, sizes) = LayoutFixture.shippingTarget()
        let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
        let edge = try XCTUnwrap(graph.edges.first {
            $0.source == LayoutFixture.id("return0") && $0.target == LayoutFixture.id("exit")
        })
        let points = try XCTUnwrap(result.edgeRoutes[edge.id]).points

        XCTAssertEqual(points.count, 6, "Down, across to its column, down the column, across to the exit: \(points)")
        let column = points[2].x
        XCTAssertEqual(points[3].x, column)
        let turnsInColumn = result.edgeRoutes.values.filter { $0.id != edge.id }.flatMap(\.points).filter { point in
            abs(point.x - column) < RouteInvariants.tolerance && point.y > points[2].y && point.y < points[3].y
        }
        XCTAssertEqual(turnsInColumn, [], "No other route turns in the column")
    }

    func testNestedLoopLanesDoNotCrossTheirDrops() throws {
        // Both branches of the loop body go back to `for items` from the same rank. The branch further from the lanes
        // takes the outer lane, so the other's drop to its lane does not cross it.
        let (graph, sizes) = LayoutFixture.shippingTarget()
        let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
        func laneX(_ source: String) throws -> CGFloat {
            let back = graph.edges.first { $0.source == LayoutFixture.id(source) && $0.kind == .loopBack }
            let edge = try XCTUnwrap(back)
            return try XCTUnwrap(result.edgeRoutes[edge.id]?.points.map(\.x).min())
        }

        XCTAssertEqual(RouteInvariants.laneCrossings(graph, result), 0)
        XCTAssertGreaterThan(try laneX("addTax"), try laneX("addPrice"), "The nearer branch takes the inner lane")
    }

    func testRandomLayoutsKeepEveryRouteInvariant() {
        var generator = SplitMix64(seed: 0x494E_5641)
        for round in 0 ..< 60 {
            let count = 3 + generator.next(below: 30)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: count + 1),
                using: &generator
            )
            let sizes = generator.next(below: 2) == 0 ? [:] : LayoutFixture.randomSizes(for: graph, using: &generator)
            let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
            RouteInvariants.assertHold(graph, result, "round \(round)")
        }
    }
}
