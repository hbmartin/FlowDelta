#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import FlowDeltaLayout
import Foundation
import XCTest

final class LayoutGeometryTests: XCTestCase {
    private let configuration = GraphLayoutConfiguration()

    func testEarlyReturnsShareOneCorridorToTheExit() throws {
        let decisions = (0 ..< 50).map { "decision\($0)" }
        let names = ["entry"] + decisions + ["exit"]
        var edges: [(String, String, FlowEdgeKind)] = [("entry", decisions[0], .fallthrough)]
        for (index, decision) in decisions.enumerated() {
            let next = index + 1 < decisions.count ? decisions[index + 1] : "exit"
            edges.append((decision, next, .conditionFalse))
            edges.append((decision, "exit", .returnFlow))
        }
        let graph = LayoutFixture.graph(names, edges)
        let result = DominatorAnchoredLayout().layout(graph: graph)
        XCTAssertLessThan(result.contentSize.width, 600)
        XCTAssertEqual(result.edgeRoutes.count, graph.edges.count)
        try assertRoutesAvoidNodes(graph, result)
    }

    func testSelfLoopStaysClearOfAdjacentRowsWhenVerticalSpacingIsSmall() throws {
        let graph = LayoutFixture.graph(
            ["entry", "body", "exit"],
            [("entry", "body", .fallthrough), ("body", "body", .loopBack), ("body", "exit", .fallthrough)]
        )
        let result = DominatorAnchoredLayout(configuration: .init(verticalSpacing: 5)).layout(graph: graph)
        try assertRoutesAvoidNodes(graph, result)
    }

    func testTallRowPushesTheNextRowBelowIt() throws {
        // 0.3 placed rank 2 at 2 × (its own height + spacing), inside the 120-point row above it.
        let graph = LayoutFixture.graph(
            ["entry", "tall", "short", "exit"],
            [("entry", "tall", .fallthrough), ("tall", "short", .fallthrough), ("short", "exit", .fallthrough)]
        )
        let sizes = [
            LayoutFixture.id("tall"): CGSize(width: 200, height: 120),
            LayoutFixture.id("short"): CGSize(width: 150, height: 40)
        ]
        let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
        let tall = try XCTUnwrap(result.nodeFrames[LayoutFixture.id("tall")])
        let short = try XCTUnwrap(result.nodeFrames[LayoutFixture.id("short")])

        XCTAssertEqual(tall.size, sizes[LayoutFixture.id("tall")])
        XCTAssertEqual(short.size, sizes[LayoutFixture.id("short")])
        XCTAssertEqual(tall.minY, configuration.contentInsets + 64 + configuration.verticalSpacing, accuracy: 0.001)
        XCTAssertEqual(short.minY, tall.maxY + configuration.verticalSpacing, accuracy: 0.001)
        RouteInvariants.assertHold(graph, result)
    }

    func testMixedHeightFramesNeverOverlapAndRanksStack() {
        var generator = SplitMix64(seed: 0x4C41_594F)
        for round in 0 ..< 60 {
            let count = 3 + generator.next(below: 30)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: count + 1),
                using: &generator
            )
            let sizes = LayoutFixture.randomSizes(for: graph, using: &generator)
            let result = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
            let frames = graph.nodes.compactMap { node in result.nodeFrames[node.id].map { (node.id, $0) } }

            XCTAssertEqual(frames.count, graph.nodes.count, "round \(round)")
            for (id, frame) in frames {
                XCTAssertEqual(frame.size, sizes[id], "round \(round): \(id) keeps its measured size")
            }
            for (offset, first) in frames.enumerated() {
                for second in frames.dropFirst(offset + 1) {
                    let overlap = first.1.intersection(second.1)
                    XCTAssertTrue(
                        overlap.isNull || overlap.width < 0.001 || overlap.height < 0.001,
                        "round \(round): \(first.0) overlaps \(second.0)"
                    )
                }
            }
            let rows = Dictionary(grouping: frames, by: { result.ranks[$0.0, default: -1] })
            for rank in rows.keys.sorted().dropLast() {
                let bottom = rows[rank, default: []].map(\.1.maxY).max() ?? 0
                let top = rows[rank + 1, default: []].map(\.1.minY).min() ?? .greatestFiniteMagnitude
                XCTAssertLessThanOrEqual(bottom + configuration.verticalSpacing, top + 0.001, "round \(round)")
            }
            RouteInvariants.assertHold(graph, result, "round \(round)")
        }
    }

    func testLongEdgesRouteThroughWaypointsBesideTheRanksTheySkip() throws {
        // `a → exit` skips b, c and d, which 0.3 drew straight through.
        let graph = LayoutFixture.graph(
            ["entry", "a", "b", "c", "d", "exit"],
            [
                ("entry", "a", .fallthrough), ("a", "b", .conditionTrue), ("b", "c", .fallthrough),
                ("c", "d", .fallthrough), ("d", "exit", .fallthrough), ("a", "exit", .returnFlow)
            ]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let edge = try XCTUnwrap(graph.edges.first { $0.kind == .returnFlow })
        let route = try XCTUnwrap(result.edgeRoutes[edge.id])
        let points = route.points

        XCTAssertFalse(route.isBackEdge)
        XCTAssertGreaterThanOrEqual(points.count, 4)
        for name in ["b", "c", "d"] {
            let frame = try XCTUnwrap(result.nodeFrames[LayoutFixture.id(name)])
            let passes = zip(points, points.dropFirst()).contains { start, end in
                start.x == end.x && min(start.y, end.y) <= frame.minY && max(start.y, end.y) >= frame.maxY
                    && (start.x < frame.minX || start.x > frame.maxX)
            }
            XCTAssertTrue(passes, "The route passes \(name)'s rank beside it: \(points)")
        }
        try assertRoutesAvoidNodes(graph, result)
    }

    func testReturnsFromAnElseIfChainRunStraightDownToTheExit() throws {
        // Each `else if` steps right of the one before; a waypoint that chased the exit stepped with it at every rank.
        var edges: [(String, String, FlowEdgeKind)] = [("entry", "c0", .fallthrough), ("tail", "exit", .fallthrough)]
        for level in 0 ..< 5 {
            edges.append(("c\(level)", "r\(level)", .conditionTrue))
            edges.append(("c\(level)", level == 4 ? "tail" : "c\(level + 1)", .conditionFalse))
            edges.append(("r\(level)", "exit", .returnFlow))
        }
        let names = ["entry"] + (0 ..< 5).flatMap { ["c\($0)", "r\($0)"] } + ["tail", "exit"]
        let graph = LayoutFixture.graph(names, edges)
        let result = DominatorAnchoredLayout().layout(graph: graph)

        for edge in graph.edges where edge.kind == .returnFlow {
            let route = try XCTUnwrap(result.edgeRoutes[edge.id])
            XCTAssertLessThanOrEqual(route.points.count, 6, "\(edge.source) turns at most once before the exit")
        }
        try assertRoutesAvoidNodes(graph, result)
    }

    func testRoutesAreOrthogonalAndNeverEnterOtherNodes() throws {
        var generator = SplitMix64(seed: 0x524F_5554)
        for _ in 0 ..< 40 {
            let count = 3 + generator.next(below: 28)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: count + 1),
                using: &generator
            )
            let result = DominatorAnchoredLayout().layout(
                graph: graph,
                nodeSizes: LayoutFixture.randomSizes(for: graph, using: &generator)
            )
            try assertRoutesAvoidNodes(graph, result)
        }
    }

    func testMedianOrderingRemovesCrossingsThatSourceOrderPackingDrew() {
        // Each branch's successor comes in the reverse source order, so packing by source order crosses every pair.
        let graph = LayoutFixture.graph(
            ["entry", "a", "b", "c", "d", "e", "f", "exit"],
            [
                ("entry", "a", .switchCase), ("entry", "b", .switchCase), ("entry", "c", .switchCase),
                ("a", "f", .fallthrough), ("b", "e", .fallthrough), ("c", "d", .fallthrough),
                ("d", "exit", .fallthrough), ("e", "exit", .fallthrough), ("f", "exit", .fallthrough)
            ]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let legacyFrames = LegacyGraphLayout.frames(graph)
        let before = LayoutFixture.adjacentRankCrossings(graph, frames: legacyFrames, ranks: result.ranks)
        let after = LayoutFixture.adjacentRankCrossings(graph, frames: result.nodeFrames, ranks: result.ranks)

        XCTAssertEqual(before, 3)
        XCTAssertLessThanOrEqual(after, before)
        XCTAssertEqual(after, 0)
        RouteInvariants.assertHold(graph, result)
    }

    func testBackEdgeLanesNestInnerLoopsCloserToTheNodes() throws {
        let graph = LayoutFixture.graph(
            ["entry", "outer", "inner", "body", "afterInner", "s1", "s2", "second", "secondBody", "exit"],
            [
                ("entry", "outer", .fallthrough),
                ("outer", "inner", .conditionTrue),
                ("inner", "body", .conditionTrue),
                ("body", "inner", .loopBack),
                ("inner", "afterInner", .conditionFalse),
                ("afterInner", "outer", .loopBack),
                ("outer", "s1", .conditionFalse),
                ("s1", "s2", .fallthrough),
                ("s2", "second", .fallthrough),
                ("second", "secondBody", .conditionTrue),
                ("secondBody", "second", .loopBack),
                ("second", "exit", .conditionFalse)
            ]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        func laneX(_ source: String, _ target: String) throws -> CGFloat {
            let edge = try XCTUnwrap(graph.edges.first {
                $0.source == LayoutFixture.id(source) && $0.target == LayoutFixture.id(target)
            })
            let route = try XCTUnwrap(result.edgeRoutes[edge.id])
            XCTAssertTrue(route.isBackEdge)
            return try XCTUnwrap(route.points.map(\.x).min())
        }
        let inner = try laneX("body", "inner")
        let outer = try laneX("afterInner", "outer")
        let second = try laneX("secondBody", "second")
        let leftmostNode = try XCTUnwrap(result.nodeFrames.values.map(\.minX).min())

        XCTAssertGreaterThan(inner, outer, "The inner loop's lane is closer to the nodes")
        XCTAssertEqual(second, inner, "A later loop whose ranks do not overlap reuses the innermost lane")
        XCTAssertEqual(outer, configuration.contentInsets, accuracy: 0.001)
        XCTAssertEqual(
            leftmostNode,
            configuration.contentInsets + 2 * configuration.backEdgeLaneSpacing,
            accuracy: 0.001,
            "Two lanes, not one per back edge"
        )
        XCTAssertLessThan(inner, leftmostNode)
        try assertRoutesAvoidNodes(graph, result)
    }

    func testLayoutIsDeterministicAcrossRunsAndInputPermutations() throws {
        var generator = SplitMix64(seed: 0x4445_5445)
        for round in 0 ..< 12 {
            let count = 8 + generator.next(below: 30)
            var graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: count + generator.next(below: count),
                using: &generator
            )
            // Parallel edges that differ only in their label tie on the model's edge order.
            graph = ControlFlowGraph(
                entityID: graph.entityID,
                nodes: graph.nodes,
                edges: graph.edges + ["x", "y"].map { label in
                    FlowEdge(source: graph.nodes[1].id, target: graph.exitID, kind: .switchCase, label: label)
                },
                entryID: graph.entryID,
                exitID: graph.exitID,
                errorExitID: graph.errorExitID
            )
            let sizes = LayoutFixture.randomSizes(for: graph, using: &generator)
            let layout = DominatorAnchoredLayout()
            let expected = layout.layout(graph: graph, nodeSizes: sizes)

            XCTAssertEqual(layout.layout(graph: graph, nodeSizes: sizes), expected, "round \(round)")
            RouteInvariants.assertHold(graph, expected, "round \(round)")
            for _ in 0 ..< 3 {
                let shuffled = try LayoutFixture.shuffled(graph, using: &generator)
                XCTAssertNotEqual(shuffled.edges, graph.edges)
                XCTAssertEqual(layout.layout(graph: shuffled, nodeSizes: sizes), expected, "round \(round)")
            }
        }
    }

    func testLeftmostNodeStartsAtTheInsetPlusLaneAllowance() throws {
        let graph = LayoutFixture.graph(
            ["entry", "a", "b", "exit"],
            [
                ("entry", "a", .conditionTrue),
                ("entry", "b", .conditionFalse),
                ("a", "exit", .fallthrough),
                ("b", "exit", .fallthrough)
            ]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let leftmost = try XCTUnwrap(result.nodeFrames.values.map(\.minX).min())
        let rightmost = try XCTUnwrap(result.nodeFrames.values.map(\.maxX).max())
        let entry = try XCTUnwrap(result.nodeFrames[graph.entryID])
        let branch = try XCTUnwrap(result.nodeFrames[LayoutFixture.id("a")])
        let other = try XCTUnwrap(result.nodeFrames[LayoutFixture.id("b")])

        XCTAssertEqual(leftmost, configuration.contentInsets, accuracy: 0.001)
        XCTAssertEqual(result.contentSize.width, rightmost + configuration.contentInsets, accuracy: 0.001)
        XCTAssertEqual(entry.midX, (branch.midX + other.midX) / 2, accuracy: 0.001, "A decision sits over its branches")
        RouteInvariants.assertHold(graph, result)
    }

    func testRelayingOutWithItsOwnAnchorsKeepsEveryFrame() throws {
        var generator = SplitMix64(seed: 0x414E_4348)
        let layout = DominatorAnchoredLayout()
        for round in 0 ..< 20 {
            let count = 4 + generator.next(below: 24)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: count),
                using: &generator
            )
            var previous = layout.layout(graph: graph)
            for relayout in 1 ... 2 {
                let anchors = previous.nodeFrames.mapValues { CGPoint(x: $0.midX, y: $0.midY) }
                let next = layout.layout(graph: graph, anchors: anchors)
                for (id, frame) in previous.nodeFrames {
                    let moved = try XCTUnwrap(next.nodeFrames[id])
                    XCTAssertEqual(moved.minX, frame.minX, accuracy: 1e-6, "round \(round).\(relayout): \(id)")
                    XCTAssertEqual(moved.minY, frame.minY, accuracy: 1e-6, "round \(round).\(relayout): \(id)")
                }
                XCTAssertEqual(next.contentSize.width, previous.contentSize.width, accuracy: 1e-6, "round \(round)")
                XCTAssertEqual(next.contentSize.height, previous.contentSize.height, "round \(round)")
                RouteInvariants.assertHold(graph, next, "round \(round).\(relayout)")
                previous = next
            }
        }
    }

    func testSelfLoopHugsItsNodeWithoutALane() throws {
        let graph = LayoutFixture.graph(
            ["entry", "spin", "exit"],
            [("entry", "spin", .fallthrough), ("spin", "spin", .loopBack), ("spin", "exit", .conditionFalse)]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let edge = try XCTUnwrap(graph.edges.first { $0.kind == .loopBack })
        let route = try XCTUnwrap(result.edgeRoutes[edge.id])
        let frame = try XCTUnwrap(result.nodeFrames[LayoutFixture.id("spin")])

        XCTAssertTrue(route.isBackEdge)
        XCTAssertEqual(route.points.first?.y, frame.maxY)
        XCTAssertEqual(route.points.last?.y, frame.minY)
        XCTAssertTrue(route.points.allSatisfy { $0.x >= frame.midX && $0.x <= frame.maxX + 16 })
        XCTAssertEqual(result.nodeFrames.values.map(\.minX).min(), configuration.contentInsets)
        RouteInvariants.assertHold(graph, result)
    }

    private func assertRoutesAvoidNodes(
        _ graph: ControlFlowGraph,
        _ result: GraphLayoutResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        for edge in graph.edges where edge.kind != .dataDependency {
            let route = try XCTUnwrap(result.edgeRoutes[edge.id], file: file, line: line)
            let segments = Array(zip(route.points, route.points.dropFirst()))
            for (start, end) in segments {
                XCTAssertTrue(start.x == end.x || start.y == end.y, "\(edge.id) is orthogonal", file: file, line: line)
            }
            for (id, frame) in result.nodeFrames where id != edge.source && id != edge.target {
                XCTAssertFalse(
                    segments.contains { LayoutFixture.segment($0.0, $0.1, entersInteriorOf: frame) },
                    "\(edge.id) passes through \(id): \(route.points)",
                    file: file,
                    line: line
                )
            }
        }
        RouteInvariants.assertHold(graph, result, file: file, line: line)
    }
}
