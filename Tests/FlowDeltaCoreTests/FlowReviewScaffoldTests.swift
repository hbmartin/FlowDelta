@testable import FlowDeltaCore
import Foundation
import XCTest

/// The 0.4 review state fields are optional, so state saved by 0.3 hosts still decodes and unset overlays add no
/// keys; decorations carry each node's state and pairing confidence.
final class FlowReviewScaffoldTests: XCTestCase {
    func testStateSavedBeforeOverlaysDecodesWithThemOff() throws {
        let saved = Data("""
        {"presentation":0,"noise":"show-all","groupsByConcern":true,"selectedFunctionName":"f()"}
        """.utf8)
        let state = try JSONDecoder().decode(FlowReviewState.self, from: saved)

        XCTAssertEqual(state, FlowReviewState(selectedFunctionName: "f()", groupsByConcern: true))
        XCTAssertNil(state.collapsesUnchanged)
        XCTAssertNil(state.showsCoverage)
        XCTAssertNil(state.highlightedPathID)
    }

    func testUnsetOverlaysAddNoKeysAndSetOnesRoundTrip() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plain = try XCTUnwrap(String(bytes: encoder.encode(FlowReviewState()), encoding: .utf8))
        for key in ["collapsesUnchanged", "showsCoverage", "highlightedPathID"] {
            XCTAssertFalse(plain.contains(key), "\(key) is written while unset: \(plain)")
        }

        let state = FlowReviewState(collapsesUnchanged: true, showsCoverage: false, highlightedPathID: "path-1")
        XCTAssertEqual(try JSONDecoder().decode(FlowReviewState.self, from: encoder.encode(state)), state)
    }

    func testDecorationsCarryEachNodesStateAndConfidence() {
        let paired = MatchConfidence(tier: .gumTree, score: 0.62)
        let function = FunctionFlowDelta(
            id: StableID(rawValue: "f"),
            entityChange: EntityChange(kind: .modified, old: nil, new: nil, confidence: nil),
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: [
                FlowNodeDelta(id: StableID(rawValue: "a"), old: nil, new: nil, state: .added, confidence: nil),
                FlowNodeDelta(id: StableID(rawValue: "m"), old: nil, new: nil, state: .modified, confidence: paired)
            ],
            edges: []
        )

        XCTAssertEqual(FlowNodeDecoration.decorations(for: function), [
            StableID(rawValue: "a"): FlowNodeDecoration(state: .added),
            StableID(rawValue: "m"): FlowNodeDecoration(state: .modified, confidence: paired)
        ])
    }
}
