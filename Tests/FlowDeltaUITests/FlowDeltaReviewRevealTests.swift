import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// A layout may place a function's entry far from the canvas origin, for example when branches are centered under
/// their decision. Showing a function scrolls its entry into the graph pane so the review never opens on empty canvas.
@MainActor
final class FlowDeltaReviewRevealTests: XCTestCase {
    func testShowingAFunctionRevealsItsEntryNode() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        view.layoutSubtreeIfNeeded()

        let projection = try XCTUnwrap(view.currentProjection)
        let layout = try XCTUnwrap(view.currentLayout)
        let entry = try XCTUnwrap(layout.nodeFrames[projection.graph.entryID])
        let visible = view.graphView.visibleRect

        XCTAssertGreaterThan(visible.width, 0)
        XCTAssertTrue(
            visible.contains(CGPoint(x: entry.midX, y: entry.midY)),
            "entry \(entry) is outside the visible graph \(visible)"
        )
    }
}
