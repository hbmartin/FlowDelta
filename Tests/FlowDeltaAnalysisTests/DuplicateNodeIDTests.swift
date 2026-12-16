@testable import FlowDeltaAnalysis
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

    /// Graphs read back from JSON that repeat IDs on both sides build a delta with one node delta per ID, and each
    /// delta holds the first node with its ID on each side.
    func testADeltaFromDecodedGraphsThatRepeatIDsOnBothSidesHoldsTheFirstNodeOfEach() throws {
        var fixture = PairingFixture()
        fixture.decodesGraphs = true
        fixture.old.nodes = [
            PairingFixture.node("kept", label: "old kept", order: 0),
            PairingFixture.node("kept", label: "old kept again", order: 1),
            PairingFixture.node("gone", label: "gone", order: 2),
            PairingFixture.node("gone", label: "gone again", order: 3)
        ]
        fixture.new.nodes = [
            PairingFixture.node("kept", label: "new kept", order: 0),
            PairingFixture.node("kept", label: "new kept again", order: 1),
            PairingFixture.node("added", label: "added", order: 2),
            PairingFixture.node("added", label: "added again", order: 3)
        ]
        fixture.old.edges = [PairingFixture.edge("kept", "gone", .fallthrough)]
        fixture.new.edges = [PairingFixture.edge("kept", "added", .fallthrough)]

        let delta = try fixture.build()

        let deltaIDs = delta.nodes.map(\.id)
        XCTAssertEqual(deltaIDs.count, Set(deltaIDs).count, "one delta per node ID")
        let statements = delta.nodes.filter { $0.old?.isSynthetic != true && $0.new?.isSynthetic != true }
        XCTAssertEqual(
            Set(statements.map { "\($0.old?.label ?? "–") → \($0.new?.label ?? "–")" }),
            ["old kept → new kept", "gone → –", "– → added"]
        )
    }

    /// Dropping repeats keeps the first node with each ID and the rest of the graph as it was: its entity, edges,
    /// entry, exits and regions. A graph that repeats no ID comes back unchanged.
    func testFirstNodeOfEachIDKeepsTheFirstNodeWithEachIDAndTheRestOfTheGraph() {
        let nodes = [
            PairingFixture.node("entry", .entry, order: 0),
            PairingFixture.node("a", label: "first a", order: 1),
            PairingFixture.node("b", label: "first b", order: 2),
            PairingFixture.node("a", label: "second a", order: 3),
            PairingFixture.node("b", label: "second b", order: 4),
            PairingFixture.node("exit", .exit, order: 5),
            PairingFixture.node("error-exit", .errorExit, order: 6)
        ]
        func graph(_ nodes: [FlowNode]) -> ControlFlowGraph {
            ControlFlowGraph(
                entityID: PairingFixture.flowID("entity"),
                nodes: nodes,
                edges: [
                    PairingFixture.edge("entry", "a", .fallthrough),
                    PairingFixture.edge("a", "b", .fallthrough),
                    PairingFixture.edge("b", "exit", .fallthrough)
                ],
                entryID: PairingFixture.flowID("entry"),
                exitID: PairingFixture.flowID("exit"),
                errorExitID: PairingFixture.flowID("error-exit"),
                regions: [PairingFixture.region(.if, owner: "branch", entry: "a", nodes: ["a", "b"])]
            )
        }
        let firsts = graph(nodes.filter { !$0.label.hasPrefix("second") })

        XCTAssertEqual(MatchedFlowDeltaBuilder.firstNodeOfEachID(graph(nodes)), firsts)
        XCTAssertEqual(MatchedFlowDeltaBuilder.firstNodeOfEachID(firsts), firsts)
    }
}
