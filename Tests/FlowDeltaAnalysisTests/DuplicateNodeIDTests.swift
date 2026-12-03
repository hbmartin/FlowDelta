import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// A graph decoded from a saved report can repeat a node ID; builders never do. A delta addresses nodes by ID, so it
/// keeps the first node with each ID rather than producing two deltas for one ID.
final class DuplicateNodeIDTests: XCTestCase {
    func testADecodedGraphThatRepeatsANodeIDBuildsOneDeltaPerID() throws {
        let report = try FlowDeltaAnalyzer().analyze(RewriteSample.swift.comparison(
            old: RewriteSample.swift.function("x = x + b"),
            new: RewriteSample.swift.function("x = x - b")
        ))
        let function = try XCTUnwrap(report.functionDeltas.first)
        let newGraph = try XCTUnwrap(function.newGraph)
        let repeated = try XCTUnwrap(newGraph.nodes.first { $0.id != newGraph.entryID && $0.id != newGraph.exitID })
        let impostor = FlowNode(id: repeated.id, kind: repeated.kind, label: "impostor", sourceOrder: Int.max)
        let decoded = ControlFlowGraph(
            entityID: newGraph.entityID,
            nodes: newGraph.nodes + [impostor],
            edges: newGraph.edges,
            entryID: newGraph.entryID,
            exitID: newGraph.exitID,
            errorExitID: newGraph.errorExitID,
            regions: newGraph.regions
        )
        XCTAssertEqual(decoded.nodes.filter { $0.id == repeated.id }.count, 2, "the fixture repeats an ID")

        let rebuilt = MatchedFlowDeltaBuilder().build(
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: function.oldGraph,
            newGraph: decoded
        )
        let expected = MatchedFlowDeltaBuilder().build(
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: function.oldGraph,
            newGraph: newGraph
        )

        let deltaIDs = rebuilt.nodes.map(\.id)
        XCTAssertEqual(deltaIDs.count, Set(deltaIDs).count, "one delta per node ID")
        XCTAssertFalse(rebuilt.nodes.contains { $0.new?.label == "impostor" }, "the first node with the ID wins")
        XCTAssertEqual(rebuilt.nodes, expected.nodes)
    }
}
