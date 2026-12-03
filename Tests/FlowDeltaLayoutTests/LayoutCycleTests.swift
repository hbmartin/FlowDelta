#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import FlowDeltaLayout
import Foundation
import XCTest

final class LayoutCycleTests: XCTestCase {
    func testBackEdgesMatchTheLegacySetBasedRuleOnReachableGraphs() {
        var generator = SplitMix64(seed: 0x4241_434B)
        var exactRounds = 0
        var irreducibleRounds = 0
        for round in 0 ..< 200 {
            let count = 2 + generator.next(below: 40)
            let graph = LayoutFixture.randomReachable(
                nodeCount: count,
                extraEdgeCount: generator.next(below: 2 * count + 1),
                using: &generator
            )
            let result = DominatorAnchoredLayout().layout(graph: graph)
            let drawnBack = Set(result.edgeRoutes.values.filter(\.isBackEdge).map(\.id))
            let legacy = LegacyGraphLayout.backEdgeIDs(graph)
            let irreducible = FlowGraphAnalysis(graph).loops.irreducibleEdgeIDs

            XCTAssertTrue(legacy.isDisjoint(with: irreducible), "round \(round)")
            XCTAssertEqual(drawnBack, legacy.union(irreducible), "round \(round)")
            RouteInvariants.assertHold(graph, result, "round \(round)")
            if irreducible.isEmpty {
                exactRounds += legacy.isEmpty ? 0 : 1
            } else {
                irreducibleRounds += 1
            }
        }
        XCTAssertGreaterThan(exactRounds, 40, "Reducible graphs with loops match the legacy rule exactly")
        XCTAssertGreaterThan(irreducibleRounds, 20, "Irreducible graphs are exercised")
    }

    func testIrreducibleCycleIsDrawnLikeABackEdge() throws {
        // `a` and `b` enter each other's cycle from the entry; the legacy rule left `b → a` forward, so ranks grew
        // with the number of relaxation passes.
        let graph = LayoutFixture.graph(
            ["entry", "a", "b", "exit"],
            [
                ("entry", "a", .conditionTrue), ("entry", "b", .conditionFalse), ("a", "b", .fallthrough),
                ("b", "a", .loopBack), ("b", "exit", .conditionFalse)
            ]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let retreating = try XCTUnwrap(graph.edges.first { $0.kind == .loopBack })

        XCTAssertTrue(LegacyGraphLayout.backEdgeIDs(graph).isEmpty)
        XCTAssertEqual(try XCTUnwrap(result.edgeRoutes[retreating.id]).isBackEdge, true)
        XCTAssertEqual(result.ranks.mapKeys(\.rawValue), ["entry": 0, "a": 1, "b": 2, "exit": 3])
        RouteInvariants.assertHold(graph, result)
    }

    func testUnreachableErrorExitSitsInTheLastRank() {
        // Every Swift graph has an error exit; when nothing throws, it has no edges at all.
        let graph = LayoutFixture.graph(
            ["entry", "work", "exit", "error"],
            [("entry", "work", .fallthrough), ("work", "exit", .fallthrough)],
            errorExit: "error"
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)

        XCTAssertEqual(result.ranks.mapKeys(\.rawValue), ["entry": 0, "work": 1, "exit": 2, "error": 2])
        RouteInvariants.assertHold(graph, result)
    }

    func testUnreachableCodeSitsJustAboveTheNodeItFallsInto() {
        // A `switch` whose every case returns leaves its join, and what follows it, unreachable.
        let live: [(String, String, FlowEdgeKind)] = [
            ("entry", "switch", .fallthrough), ("switch", "one", .switchCase), ("switch", "two", .switchCase),
            ("one", "return1", .fallthrough), ("two", "return2", .fallthrough),
            ("return1", "exit", .returnFlow), ("return2", "exit", .returnFlow)
        ]
        let names = ["entry", "switch", "one", "return1", "two", "return2", "join", "after", "exit"]
        let graph = LayoutFixture.graph(
            names,
            live + [("join", "after", .fallthrough), ("after", "exit", .fallthrough)]
        )
        let liveOnly = LayoutFixture.graph(names.filter { $0 != "join" && $0 != "after" }, live)
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let ranks = result.ranks.mapKeys(\.rawValue)
        let liveRanks = DominatorAnchoredLayout().layout(graph: liveOnly).ranks.mapKeys(\.rawValue)
        RouteInvariants.assertHold(graph, result)

        XCTAssertEqual(ranks.filter { liveRanks[$0.key] != nil }, liveRanks, "Dead code leaves live ranks alone")
        XCTAssertEqual(ranks["after"], ranks["exit"].map { $0 - 1 })
        XCTAssertEqual(ranks["join"], ranks["exit"].map { $0 - 2 })
    }

    func testUnreachableCycleBreaksOnlyItsRetreatingEdge() throws {
        // A loop after a `return`: the legacy rule marked every edge out of `header`, `body` and `after` as a back
        // edge.
        let graph = LayoutFixture.graph(
            ["entry", "return", "header", "body", "after", "exit"],
            [
                ("entry", "return", .fallthrough), ("return", "exit", .returnFlow),
                ("header", "body", .conditionTrue), ("body", "header", .loopBack),
                ("header", "after", .conditionFalse), ("after", "exit", .fallthrough)
            ]
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let drawnBack = Set(result.edgeRoutes.values.filter(\.isBackEdge).map(\.id))
        let loopBack = try XCTUnwrap(graph.edges.first { $0.kind == .loopBack })

        XCTAssertEqual(LegacyGraphLayout.backEdgeIDs(graph).count, 4, "Every edge leaving the cycle, and on to exit")
        XCTAssertEqual(drawnBack, [loopBack.id])
        let ranks = result.ranks.mapKeys(\.rawValue)
        XCTAssertLessThan(try XCTUnwrap(ranks["header"]), try XCTUnwrap(ranks["body"]))
        XCTAssertLessThan(try XCTUnwrap(ranks["header"]), try XCTUnwrap(ranks["after"]))
        XCTAssertLessThan(try XCTUnwrap(ranks["after"]), try XCTUnwrap(ranks["exit"]))
        XCTAssertEqual(ranks["entry"], 0)
        RouteInvariants.assertHold(graph, result)
    }

    func testGraphWithoutItsEntryStillLaysOutEveryNode() {
        var graph = LayoutFixture.graph(
            ["a", "b", "c"],
            [("a", "b", .fallthrough), ("b", "c", .fallthrough), ("c", "a", .loopBack)],
            entry: "a",
            exit: "c"
        )
        graph = ControlFlowGraph(
            entityID: graph.entityID,
            nodes: graph.nodes,
            edges: graph.edges,
            entryID: LayoutFixture.id("missing"),
            exitID: graph.exitID,
            errorExitID: graph.errorExitID
        )
        let result = DominatorAnchoredLayout().layout(graph: graph)

        XCTAssertEqual(result.nodeFrames.count, 3)
        XCTAssertEqual(result.edgeRoutes.values.count(where: \.isBackEdge), 1)
        XCTAssertEqual(result.ranks.mapKeys(\.rawValue), ["a": 0, "b": 1, "c": 2])
        RouteInvariants.assertHold(graph, result)
    }
}

private extension Dictionary {
    func mapKeys<NewKey: Hashable>(_ transform: (Key) -> NewKey) -> [NewKey: Value] {
        [NewKey: Value](uniqueKeysWithValues: map { (transform($0.key), $0.value) })
    }
}
