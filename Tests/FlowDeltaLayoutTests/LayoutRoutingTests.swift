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
        let header = try XCTUnwrap(result.nodeFrames[LayoutFixture.id("forItems")]).midX
        func lane(_ source: String) throws -> (x: CGFloat, sourceX: CGFloat) {
            let back = graph.edges.first { $0.source == LayoutFixture.id(source) && $0.kind == .loopBack }
            let edge = try XCTUnwrap(back)
            let points = try XCTUnwrap(result.edgeRoutes[edge.id]).points
            let x = try XCTUnwrap(points.map(\.x).max { abs($0 - header) < abs($1 - header) })
            return try (x, XCTUnwrap(result.nodeFrames[edge.source]).midX)
        }
        let tax = try lane("addTax")
        let price = try lane("addPrice")
        let taxIsNearer = (tax.sourceX - price.sourceX) * (tax.x - header) > 0
        let (nearer, further) = taxIsNearer ? (tax, price) : (price, tax)

        XCTAssertEqual(RouteInvariants.laneCrossings(graph, result), 0)
        XCTAssertEqual((tax.x - header).sign, (price.x - header).sign, "Both lanes are on one side")
        XCTAssertLessThan(abs(nearer.x - header), abs(further.x - header), "The nearer branch takes the inner lane")
    }

    func testLoopLanesStayClearOfTheEarlyReturnsColumn() throws {
        // The return's column lay between the lanes and the nodes, so each lane's turns crossed it, and the lanes'
        // turns below the loop crossed the drop from `if priority` too.
        let (graph, sizes) = LayoutFixture.shippingTarget()
        let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
        let early = try XCTUnwrap(graph.edges.first {
            $0.source == LayoutFixture.id("return0") && $0.target == LayoutFixture.id("exit")
        })

        XCTAssertEqual(RouteInvariants.laneCrossingsWithOtherEdges(graph, result, only: early.id), 0)
        XCTAssertEqual(RouteInvariants.laneCrossingsWithOtherEdges(graph, result), 0)
    }

    func testCheckoutReviewGraphKeepsEveryRouteInvariantWithItsDataDependencies() {
        // Collapsed, the data dependency from `var total` into `return total` ran down the false branch's column
        // and hid under it.
        let engine = DominatorAnchoredLayout()
        let (graph, sizes) = LayoutFixture.checkout(collapsed: false)
        let expanded = engine.layout(graph: graph, nodeSizes: sizes)
        RouteInvariants.assertHold(graph, expanded, "expanded")

        // The review lays the collapsed graph out anchored on the expanded one's centers.
        let (summarized, summarySizes) = LayoutFixture.checkout(collapsed: true)
        let anchors = expanded.nodeFrames.mapValues { CGPoint(x: $0.midX, y: $0.midY) }
        let collapsed = engine.layout(graph: summarized, nodeSizes: summarySizes, anchors: anchors)
        RouteInvariants.assertHold(summarized, collapsed, "collapsed")
        RouteInvariants.assertHold(summarized, engine.layout(graph: summarized, nodeSizes: summarySizes), "unanchored")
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

    func testRandomLayoutsWithManyDataDependenciesKeepEveryRouteInvariantAndTheirFrames() {
        var generator = SplitMix64(seed: 0x4441_5441)
        let engine = DominatorAnchoredLayout()
        for round in 0 ..< 40 {
            let count = 3 + generator.next(below: 20)
            let control = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: count + 1),
                using: &generator
            )
            var pairs: Set<[Int]> = []
            var edges = control.edges
            for _ in 0 ..< count {
                let pair = [generator.next(below: count), generator.next(below: count)]
                guard pairs.insert(pair).inserted else { continue }
                let ids = pair.map { LayoutFixture.id("n\($0)") }
                edges.append(FlowEdge(source: ids[0], target: ids[1], kind: .dataDependency))
            }
            let graph = ControlFlowGraph(
                entityID: control.entityID,
                nodes: control.nodes,
                edges: edges,
                entryID: control.entryID,
                exitID: control.exitID,
                errorExitID: control.errorExitID
            )
            let sizes = generator.next(below: 2) == 0 ? [:] : LayoutFixture.randomSizes(for: graph, using: &generator)
            let result = engine.layout(graph: graph, nodeSizes: sizes)
            RouteInvariants.assertHold(graph, result, "round \(round)")

            // Data dependencies never move a node: the frames match the layout without them.
            let bare = engine.layout(graph: control, nodeSizes: sizes)
            for (id, frame) in bare.nodeFrames {
                XCTAssertEqual(result.nodeFrames[id]?.minX ?? -1, frame.minX, accuracy: 0.01, "round \(round)")
            }
        }
    }
}
