import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

final class FunctionDeltaProjectionTests: XCTestCase {
    func testProjectionKeepsHowANodeWasSynthesized() throws {
        let synthesis = FlowNodeSynthesis(role: "for-exit", ownerSyntaxID: StableID(rawValue: "loop"))
        let nodes = [
            FlowNode(id: StableID(rawValue: "entry"), kind: .entry, label: "Entry", sourceOrder: 0),
            FlowNode(
                id: StableID(rawValue: "join"),
                kind: .basicBlock,
                label: "after for",
                sourceOrder: 1,
                synthesis: synthesis
            ),
            FlowNode(id: StableID(rawValue: "exit"), kind: .exit, label: "Exit", sourceOrder: 2),
            FlowNode(id: StableID(rawValue: "error"), kind: .errorExit, label: "Error Exit", sourceOrder: 3)
        ]
        let graph = ControlFlowGraph(
            entityID: StableID(rawValue: "entity"),
            nodes: nodes,
            edges: [],
            entryID: StableID(rawValue: "entry"),
            exitID: StableID(rawValue: "exit"),
            errorExitID: StableID(rawValue: "error")
        )
        let delta = FunctionFlowDelta(
            id: StableID(rawValue: "function"),
            entityChange: EntityChange(kind: .modified, old: nil, new: nil, confidence: nil),
            editScript: nil,
            oldGraph: graph,
            newGraph: graph,
            nodes: nodes.map { FlowNodeDelta(id: $0.id, old: $0, new: $0, state: .retained, causality: []) },
            edges: []
        )

        let projection = FunctionDeltaProjection(delta)

        let join = try XCTUnwrap(projection.graph.nodes.first { $0.id == StableID(rawValue: "join") })
        XCTAssertEqual(join.synthesis, synthesis)
        XCTAssertTrue(join.isStructural)
    }
}
