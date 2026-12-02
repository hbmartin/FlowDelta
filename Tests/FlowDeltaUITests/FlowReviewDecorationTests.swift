import AppKit
import FlowDeltaCore
import FlowDeltaLayout
@testable import FlowDeltaUI
import XCTest

/// The Delta presentation decides every node's look through one decoration pipeline, and the graph view draws a
/// decoration exactly as it drew the bare state before.
@MainActor
final class FlowReviewDecorationTests: XCTestCase {
    func testDeltaDecorationsCarryEveryProjectedStateAndConfidence() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        let projection = try XCTUnwrap(view.currentProjection)

        let decorations = view.decorations(for: projection)

        XCTAssertEqual(decorations.mapValues(\.state), projection.states.mapValues { $0 })
        for (id, nodeDelta) in projection.nodeDeltas {
            XCTAssertEqual(decorations[id]?.confidence, nodeDelta.confidence, id.rawValue)
            XCTAssertNil(decorations[id]?.coverage)
            XCTAssertNil(decorations[id]?.summaryCount)
        }
    }

    func testOverlaysAreOffAndUnreportedByDefault() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())

        XCTAssertEqual(view.overlays, ReviewOverlayState())
        XCTAssertNil(view.state.collapsesUnchanged)
        XCTAssertNil(view.state.showsCoverage)
        XCTAssertNil(view.state.highlightedPathID)
    }

    func testADecorationDrawsLikeItsBareState() {
        let graph = ControlFlowGraph(
            entityID: StableID(rawValue: "e"),
            nodes: [
                FlowNode(id: StableID(rawValue: "entry"), kind: .entry, label: "Entry", sourceOrder: 0),
                FlowNode(id: StableID(rawValue: "work"), kind: .basicBlock, label: "work()", sourceOrder: 1),
                FlowNode(id: StableID(rawValue: "exit"), kind: .exit, label: "Exit", sourceOrder: 2)
            ],
            edges: [
                edge("e1", from: "entry", to: "work"),
                edge("e2", from: "work", to: "exit")
            ],
            entryID: StableID(rawValue: "entry"),
            exitID: StableID(rawValue: "exit"),
            errorExitID: StableID(rawValue: "error")
        )
        let layout = DominatorAnchoredLayout().layout(graph: graph)
        let byState = FlowGraphView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        let byDecoration = FlowGraphView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))

        byState.display(graph: graph, layout: layout, nodeStates: [StableID(rawValue: "work"): .modified])
        byDecoration.display(
            graph: graph,
            layout: layout,
            decorations: [StableID(rawValue: "work"): FlowNodeDecoration(state: .modified)]
        )

        XCTAssertEqual(byState.renderedStableIDs, byDecoration.renderedStableIDs)
        XCTAssertEqual(fills(of: byState), fills(of: byDecoration))
    }

    private func edge(_ id: String, from source: String, to target: String) -> FlowEdge {
        FlowEdge(
            id: StableID(rawValue: id),
            source: StableID(rawValue: source),
            target: StableID(rawValue: target),
            kind: .fallthrough
        )
    }

    private func fills(of view: FlowGraphView) -> [String] {
        view.subviews.compactMap { subview in
            guard let shape = subview.layer?.sublayers?.compactMap({ $0 as? CAShapeLayer }).first else { return nil }
            return "\(subview.accessibilityIdentifier()):\(shape.fillColor.map { "\($0.components ?? [])" } ?? "nil")"
        }.sorted()
    }
}
