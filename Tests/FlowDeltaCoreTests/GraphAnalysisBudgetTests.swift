@testable import FlowDeltaCore
import XCTest

final class GraphAnalysisBudgetTests: XCTestCase {
    func testGraphAnalysisBudget() {
        var generator = SplitMix64(seed: 500)
        let graph = TestGraph.random(nodeCount: 500, reachableCount: 500, extraEdgeCount: 1501, using: &generator)
        XCTAssertEqual(graph.nodes.count, 500)
        XCTAssertEqual(graph.edges.count, 2000)

        let clock = ContinuousClock()
        var fastest = Duration.seconds(60)
        var analysis = FlowGraphAnalysis(graph)
        for _ in 0 ..< 5 {
            let elapsed = clock.measure { analysis = FlowGraphAnalysis(graph) }
            fastest = min(fastest, elapsed)
        }
        XCTAssertEqual(analysis.acyclicTopologicalOrder.count, 500)

        #if DEBUG
            // Debug builds are unoptimized; the 5 ms budget applies to release builds.
            let budget = Duration.milliseconds(250)
        #else
            let budget = Duration.milliseconds(5)
        #endif
        XCTAssertLessThanOrEqual(fastest, budget, "Analyzing 500 nodes and 2000 edges took \(fastest)")
    }
}
