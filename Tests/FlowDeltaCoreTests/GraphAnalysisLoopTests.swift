@testable import FlowDeltaCore
import XCTest

final class GraphAnalysisLoopTests: XCTestCase {
    func testBackEdgesMatchSetBasedDominators() {
        var generator = SplitMix64(seed: 0x464C_4F57)
        var graphsWithBackEdges = 0
        for round in 0 ..< 240 {
            let count = 2 + generator.next(below: 40)
            let graph = TestGraph.random(
                nodeCount: count,
                reachableCount: count,
                extraEdgeCount: generator.next(below: 2 * count + 1),
                using: &generator
            )
            let expected = Self.setBasedBackEdgeIDs(graph)
            let loops = FlowGraphAnalysis(graph).loops

            XCTAssertEqual(loops.backEdgeIDs, expected, "round \(round)")
            XCTAssertTrue(loops.backEdgeIDs.isDisjoint(with: loops.irreducibleEdgeIDs), "round \(round)")
            XCTAssertEqual(Set(loops.loops.flatMap(\.backEdgeIDs)), loops.backEdgeIDs, "round \(round)")
            graphsWithBackEdges += expected.isEmpty ? 0 : 1
        }
        XCTAssertGreaterThan(graphsWithBackEdges, 100, "The random graphs exercise loops")
    }

    func testIrreducibleEdgesAreReported() throws {
        // `a` and `b` enter each other's cycle from the entry, so neither dominates the other.
        let graph = TestGraph.make(
            ["entry", "a", "b", "h", "body", "exit"],
            [
                ("entry", "a", .conditionTrue),
                ("entry", "b", .conditionFalse),
                ("a", "b", .fallthrough),
                ("b", "a", .loopBack),
                ("b", "h", .conditionFalse),
                ("h", "body", .conditionTrue),
                ("body", "h", .loopBack),
                ("h", "exit", .conditionFalse)
            ]
        )
        let loops = FlowGraphAnalysis(graph).loops

        XCTAssertEqual(loops.irreducibleEdgeIDs, [graph.edge("b", "a").id])
        XCTAssertEqual(loops.backEdgeIDs, [graph.edge("body", "h").id])
        XCTAssertEqual(
            loops.loops,
            [NaturalLoop(header: node("h"), backEdgeIDs: [graph.edge("body", "h").id], body: ["h", "body"].map(node))]
        )
        XCTAssertEqual(try XCTUnwrap(loops.innermostLoop(containing: node("body"))).header, node("h"))
        XCTAssertNil(loops.innermostLoop(containing: node("a")), "An irreducible cycle is not a natural loop")
    }

    func testLoopForestNestsLoopsAndMergesBackEdgesPerHeader() throws {
        // for … { while … { x; if … { continue } } }
        let graph = TestGraph.make(
            ["entry", "outer", "inner", "x", "skip", "after", "exit"],
            [
                ("entry", "outer", .fallthrough),
                ("outer", "inner", .conditionTrue),
                ("outer", "exit", .conditionFalse),
                ("inner", "x", .conditionTrue),
                ("inner", "after", .conditionFalse),
                ("x", "skip", .conditionTrue),
                ("x", "inner", .loopBack),
                ("skip", "inner", .continueFlow),
                ("after", "outer", .loopBack)
            ]
        )
        let loops = FlowGraphAnalysis(graph).loops

        XCTAssertEqual(loops.loops.map(\.header), ["outer", "inner"].map(node))
        XCTAssertEqual(loops.loops[0].body, ["outer", "inner", "x", "skip", "after"].map(node))
        XCTAssertEqual(loops.loops[1].body, ["inner", "x", "skip"].map(node))
        XCTAssertEqual(
            loops.loops[1].backEdgeIDs,
            [graph.edge("skip", "inner").id, graph.edge("x", "inner").id].sorted()
        )
        XCTAssertEqual(try XCTUnwrap(loops.innermostLoop(containing: node("skip"))).header, node("inner"))
        XCTAssertEqual(try XCTUnwrap(loops.innermostLoop(containing: node("after"))).header, node("outer"))
        XCTAssertNil(loops.innermostLoop(containing: node("exit")))
    }

    func testAcyclicTopologicalOrderRespectsForwardEdges() {
        // `u` is unreachable and sorts before `exit` in the graph, but comes last in the order.
        let graph = TestGraph.make(
            ["entry", "a", "c", "b", "d", "u", "exit"],
            [
                ("entry", "a", .fallthrough),
                ("a", "b", .conditionTrue),
                ("a", "c", .conditionFalse),
                ("b", "d", .fallthrough),
                ("c", "d", .fallthrough),
                ("d", "a", .loopBack),
                ("d", "exit", .conditionFalse),
                ("u", "exit", .fallthrough),
                ("u", "u", .loopBack)
            ]
        )
        XCTAssertEqual(
            FlowGraphAnalysis(graph).acyclicTopologicalOrder,
            ["entry", "a", "c", "b", "d", "exit", "u"].map(node),
            "Ready nodes are taken in graph order"
        )

        var generator = SplitMix64(seed: 7)
        for round in 0 ..< 200 {
            let count = 2 + generator.next(below: 40)
            let graph = TestGraph.random(
                nodeCount: count,
                reachableCount: max(1, count - generator.next(below: 4)),
                extraEdgeCount: generator.next(below: 3 * count),
                using: &generator
            )
            let analysis = FlowGraphAnalysis(graph)
            let order = analysis.acyclicTopologicalOrder
            XCTAssertEqual(order.sorted(), graph.nodes.map(\.id).sorted(), "round \(round)")
            let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
            let reachable = analysis.index.reachable(from: graph.entryID)
            let retreating = analysis.loops.backEdgeIDs.union(analysis.loops.irreducibleEdgeIDs)
            for edge in analysis.index.edges where reachable.contains(edge.source) && !retreating.contains(edge.id) {
                XCTAssertLessThan(
                    position[edge.source, default: 0],
                    position[edge.target, default: 0],
                    "round \(round)"
                )
            }
            let unreachable = graph.nodes.map(\.id).filter { !reachable.contains($0) }
            XCTAssertEqual(Array(order.suffix(unreachable.count)), unreachable, "round \(round)")
        }
    }

    /// GraphLayout's rule: dominator sets by iterative intersection from the entry over control edges, and an
    /// edge is a back edge when its target dominates its source.
    private static func setBasedBackEdgeIDs(_ graph: ControlFlowGraph) -> Set<StableID> {
        let edges = graph.edges.filter { $0.kind != .dataDependency }
        let all = Set(graph.nodes.map(\.id))
        var dominators = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, all) })
        dominators[graph.entryID] = [graph.entryID]
        var changed = true
        while changed {
            changed = false
            for current in graph.nodes where current.id != graph.entryID {
                let predecessors = edges.filter { $0.target == current.id }.map(\.source)
                var next = predecessors.first.map { dominators[$0, default: all] } ?? []
                for predecessor in predecessors.dropFirst() {
                    next.formIntersection(dominators[predecessor, default: all])
                }
                next.insert(current.id)
                if next != dominators[current.id] {
                    dominators[current.id] = next
                    changed = true
                }
            }
        }
        return Set(edges.compactMap { dominators[$0.source]?.contains($0.target) == true ? $0.id : nil })
    }
}
