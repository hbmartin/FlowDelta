@testable import FlowDeltaCore
import XCTest

/// How a graph is prepared for paths: which edges are cut, the order paths are counted in, and what is skipped.
final class PathDeltaGraphTests: XCTestCase {
    /// A lookup for a function delta with these graphs and no node or edge deltas, so nothing changed.
    private func lookup(old: ControlFlowGraph?, new: ControlFlowGraph?) -> FlowPathDeltaLookup {
        let fixture = PathFixture.function(old: nil, new: nil)
        return FlowPathDeltaLookup(FunctionFlowDelta(
            id: fixture.id,
            entityChange: fixture.entityChange,
            editScript: nil,
            oldGraph: old,
            newGraph: new,
            nodes: [],
            edges: []
        ))
    }

    func testCutEdgesAndOrderMatchGraphAnalysis() {
        var generator = SplitMix64(seed: 17)
        for round in 0 ..< 40 {
            let graph = TestGraph.random(nodeCount: 30, reachableCount: 24, extraEdgeCount: 25, using: &generator)
            let analysis = FlowGraphAnalysis(graph)
            let paths = FlowPathGraph(graph, side: .new, lookup: lookup(old: nil, new: graph))

            XCTAssertEqual(paths.retreating, analysis.loops.isRetreating, "Round \(round)")
            let reachableOrder = analysis.acyclicTopologicalOrder.filter(analysis.dominators.isReachable)
            XCTAssertEqual(
                paths.topologicalOrder,
                reachableOrder.compactMap(paths.index.position(of:)),
                "Round \(round)"
            )
        }
    }

    func testGraphWithoutChangesIsCountedButNotPreparedForSearch() {
        let graph = TestGraph.guardLoopIf
        let paths = FlowPathGraph(graph, side: .old, lookup: lookup(old: graph, new: nil))

        XCTAssertFalse(paths.hasChange)
        XCTAssertEqual(paths.orderedOutgoing, [])
        XCTAssertEqual(paths.branchKeys, [])
        // From the entry: the guard's else, then the loop's exit and its two cut back edges; from the header: three.
        XCTAssertEqual(paths.pathCount(), 7)
        XCTAssertEqual(FlowPathSearch(graph: paths, budget: 100).paths.count, 0)
    }
}
