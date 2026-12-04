import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// A layout may place a function's entry far from the canvas origin, for example when branches are centered under
/// their decision. Showing a function scrolls its entry into the graph pane so the review never opens on empty canvas.
/// When the entry and the first change still show that way, it opens on the graph's leading edge, so the back-edge
/// lanes left of the nodes show too.
@MainActor
final class FlowDeltaReviewRevealTests: XCTestCase {
    func testShowingAFunctionShowsItsLeadingEdgeAndLanesWhileTheEntryAndFirstChangeStillShow() throws {
        let view = try shownShippingReview(width: 1280)
        let projection = try XCTUnwrap(view.currentProjection)
        let layout = try XCTUnwrap(view.currentLayout)
        let visible = view.graphView.visibleRect
        let lanes = layout.edgeRoutes.values.filter(\.isBackEdge).flatMap(\.points)
        XCTAssertFalse(lanes.isEmpty, "The loop draws back-edge lanes")
        XCTAssertLessThan(visible.width, layout.contentSize.width, "The graph is wider than its pane")
        // Everything lies inside the document, so scrolling alone decides what shows.
        let points = layout.edgeRoutes.values.flatMap(\.points)
        XCTAssertTrue(points.allSatisfy { $0.x >= 0 && $0.y >= 0 })
        XCTAssertTrue(layout.nodeFrames.values.allSatisfy { $0.minX >= 0 && $0.minY >= 0 })

        XCTAssertEqual(visible.minX, 0, "The graph's leading edge shows")
        XCTAssertTrue(lanes.allSatisfy { $0.x >= visible.minX && $0.x <= visible.maxX }, "\(lanes) in \(visible)")
        let leftmost = try XCTUnwrap(layout.nodeFrames.values.map(\.minX).min())
        XCTAssertGreaterThanOrEqual(leftmost, visible.minX)
        let entry = try XCTUnwrap(layout.nodeFrames[projection.graph.entryID])
        XCTAssertTrue(visible.contains(entry), "entry \(entry) in \(visible)")
        let firstChange = try XCTUnwrap(view.graphView.nodeReadingOrder.first { id in
            [.added, .removed, .modified].contains(projection.states[id])
        })
        let change = try XCTUnwrap(layout.nodeFrames[firstChange])
        XCTAssertTrue(change.minX >= visible.minX && change.maxX <= visible.maxX, "change \(change) in \(visible)")
    }

    func testANarrowPaneCentersTheEntryWhenTheLeadingEdgeWouldHideIt() throws {
        let view = try shownShippingReview(width: 1000)
        let projection = try XCTUnwrap(view.currentProjection)
        let entry = try XCTUnwrap(view.currentLayout?.nodeFrames[projection.graph.entryID])
        let visible = view.graphView.visibleRect
        XCTAssertGreaterThan(entry.maxX, visible.width, "From the leading edge, the entry would not fully show")

        XCTAssertTrue(visible.contains(entry), "entry \(entry) in \(visible)")
        XCTAssertEqual(visible.midX, entry.midX, accuracy: 1)
    }

    func testTheRevealStopsFollowingThePaneOnceTheGraphScrollsToANode() throws {
        let view = try shownShippingReview(width: 1280)
        let graph = view.graphView
        let last = try XCTUnwrap(graph.nodeReadingOrder.last)
        let frame = try XCTUnwrap(view.currentLayout?.nodeFrames[last])
        XCTAssertFalse(graph.visibleRect.contains(frame), "The last node starts out of view")
        graph.scrollNode(withStableIDToVisible: last.rawValue)
        XCTAssertTrue(graph.visibleRect.contains(frame))

        view.setFrameSize(NSSize(width: 1300, height: 840))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(graph.visibleRect.contains(frame), "Resizing keeps the node in view")
    }

    func testPublicRevealCentersTheRequestedNode() throws {
        let view = try shownShippingReview(width: 1280)
        let graph: FlowGraphView = view.graphView
        let projection = try XCTUnwrap(view.currentProjection)
        let id = projection.graph.entryID
        let entry = try XCTUnwrap(view.currentLayout?.nodeFrames[id])
        XCTAssertEqual(graph.visibleRect.minX, 0, "The default reveal starts at the leading edge")

        graph.revealNode(withStableID: id.rawValue)

        XCTAssertTrue(graph.visibleRect.contains(entry))
        XCTAssertEqual(graph.visibleRect.midX, entry.midX, accuracy: 1)
    }

    func testPublicRevealWaitsUntilTheClipViewHasSize() throws {
        let review = try shownShippingReview(width: 1280)
        let projection = try XCTUnwrap(review.currentProjection)
        let layout = try XCTUnwrap(review.currentLayout)
        let entry = try XCTUnwrap(layout.nodeFrames[projection.graph.entryID])
        let clip = NSClipView(frame: .zero)
        let graph = FlowGraphView(frame: .zero)
        clip.documentView = graph
        graph.display(graph: projection.graph, layout: layout, animated: false)
        XCTAssertTrue(graph.visibleRect.isEmpty)

        graph.revealNode(withStableID: projection.graph.entryID.rawValue)
        clip.setFrameSize(NSSize(width: 200, height: 220))
        graph.resize(withOldSuperviewSize: .zero)

        XCTAssertTrue(graph.visibleRect.contains(entry))
        XCTAssertEqual(graph.visibleRect.midX, entry.midX, accuracy: 1)
    }

    func testTheRevealStopsFollowingThePaneWhenTheRunLoopTurns() throws {
        let view = try shownShippingReview(width: 1280)
        let turned = expectation(description: "The run loop turns")
        DispatchQueue.main.async { turned.fulfill() }
        wait(for: [turned], timeout: 5)
        let scrollView = try XCTUnwrap(view.graphView.enclosingScrollView)
        scrollView.contentView.scroll(to: NSPoint(x: 40, y: 300))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        view.setFrameSize(NSSize(width: 1300, height: 840))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.graphView.visibleRect.minY, 300, accuracy: 1, "The reader's scrolling stays")
        XCTAssertEqual(view.graphView.visibleRect.minX, 40, accuracy: 1)
    }

    private func shownShippingReview(width: CGFloat) throws -> FlowDeltaReviewView {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: width, height: 820))
        view.reducesMotionOverride = true
        try view.display(makeShippingReport())
        view.layoutSubtreeIfNeeded()
        return view
    }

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
