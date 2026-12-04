import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Tab moves through the review in visual order: the header controls, the tangled and walkthrough bars, the triage
/// list, the detail header, the graph bar (Collapse Unchanged, Paths, Coverage, Zoom, Fit), the graphs on screen and
/// the source. AppKit skips hidden and disabled controls, and buttons unless Full Keyboard Access is on.
@MainActor
final class ReviewTabLoopTests: XCTestCase {
    private static let loop = [
        "FlowDelta.Review.HiddenNoise", "FlowDelta.Review.Noise", "FlowDelta.Review.GroupByConcern",
        "FlowDelta.Review.Walkthrough", "FlowDelta.Review.TangledBanner.Group",
        "FlowDelta.Review.Walkthrough.Previous", "FlowDelta.Review.Walkthrough.Next",
        "FlowDelta.Review.Walkthrough.Done", "FlowDelta.Review.Triage", "FlowDelta.Review.Presentation",
        "FlowDelta.Review.Slice", "FlowDelta.Review.SliceDirection", "FlowDelta.Review.CollapseUnchanged",
        "FlowDelta.Review.Paths", "FlowDelta.Review.Coverage", "FlowDelta.Review.ZoomOut", "FlowDelta.Review.ZoomIn",
        "FlowDelta.Review.Fit",
        "FlowDelta.Review.Graph", "FlowDelta.Review.Source"
    ]

    func testTabVisitsTheReviewInVisualOrder() throws {
        let (window, view) = try windowedReview()
        XCTAssertEqual(chain(from: view.hiddenNoiseButton).map { $0.accessibilityIdentifier() }, Self.loop)
        XCTAssertTrue(view.sourceView.textView.nextKeyView === view.hiddenNoiseButton, "The loop closes")
        XCTAssertTrue(window.initialFirstResponder === view.tableView, "So AppKit keeps the loop when showing it")

        // Tab from the source wraps to the first control that can take focus, ahead of the graph.
        XCTAssertTrue(window.makeFirstResponder(view.sourceView.textView))
        window.selectNextKeyView(nil)
        let focused = try XCTUnwrap(window.firstResponder as? NSView)
        let index = try XCTUnwrap(Self.loop.firstIndex(of: focused.accessibilityIdentifier()))
        XCTAssertLessThan(index, try XCTUnwrap(Self.loop.firstIndex(of: "FlowDelta.Review.Graph")))

        view.setPresentation(.beforeAfter)
        var expected = Self.loop
        expected.insert("FlowDelta.Review.ComparisonGraph", at: expected.count - 1)
        XCTAssertEqual(chain(from: view.hiddenNoiseButton).map { $0.accessibilityIdentifier() }, expected)
        view.setPresentation(.delta)
        XCTAssertEqual(chain(from: view.hiddenNoiseButton).map { $0.accessibilityIdentifier() }, Self.loop)
    }

    func testAHostsInitialFirstResponderIsKept() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        try view.display(makeShippingReport())
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.initialFirstResponder = view.sourceView.textView
        window.contentView = view
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        XCTAssertTrue(window.initialFirstResponder === view.sourceView.textView)
        XCTAssertEqual(chain(from: view.hiddenNoiseButton).map { $0.accessibilityIdentifier() }, Self.loop)
    }

    func testRebuildingAnEmbeddedReviewKeepsBothHostLinks() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        try view.display(makeShippingReport())
        let host = NSView(frame: view.frame)
        host.addSubview(view)
        let before = NSTextView(frame: NSRect(x: 5, y: 5, width: 100, height: 20))
        let after = NSTextView(frame: NSRect(x: 110, y: 5, width: 100, height: 20))
        host.addSubview(before)
        host.addSubview(after)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.initialFirstResponder = before
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }

        before.nextKeyView = view.hiddenNoiseButton
        view.sourceView.textView.nextKeyView = after
        after.nextKeyView = before
        view.setShowsCoverage(false)
        view.setPresentation(.beforeAfter)

        XCTAssertTrue(before.nextKeyView === view.hiddenNoiseButton)
        XCTAssertTrue(view.hiddenNoiseButton.previousKeyView === before)
        XCTAssertTrue(view.sourceView.textView.nextKeyView === after)
        XCTAssertTrue(after.previousKeyView === view.sourceView.textView)
        XCTAssertTrue(window.makeFirstResponder(view.sourceView.textView))
        window.selectNextKeyView(nil)
        XCTAssertTrue(window.firstResponder === after)
        window.selectPreviousKeyView(nil)
        XCTAssertTrue(window.firstResponder === view.sourceView.textView)
    }

    func testEachRowOfTheLoopReadsLeftToRight() throws {
        let (window, view) = try windowedReview()
        // Show every bar, so each control has a place on screen.
        view.walkthroughBar.isHidden = false
        view.tangledBanner.isHidden = false
        view.hiddenNoiseButton.isHidden = false
        window.contentView?.layoutSubtreeIfNeeded()
        let rows: [[NSView]] = [
            [view.hiddenNoiseButton, view.noisePopUp, view.groupCheckbox, view.walkthroughButton],
            [view.walkthroughPreviousButton, view.walkthroughNextButton, view.walkthroughDoneButton],
            [view.modeControl, view.sliceButton, view.sliceDirectionControl],
            [
                view.collapseUnchangedButton,
                view.pathsPopUp,
                view.coverageButton,
                view.zoomOutButton,
                view.zoomInButton,
                view.fitButton
            ]
        ]
        let frame = { (control: NSView) in control.convert(control.bounds, to: nil) }
        for row in rows {
            let frames = row.map(frame)
            XCTAssertTrue(
                zip(frames, frames.dropFirst()).allSatisfy { $0.midX < $1.midX },
                row.map { $0.accessibilityIdentifier() }.joined(separator: ", ")
            )
        }
        // Rows read top to bottom: the header, the bars, then the detail header above the graph bar. Window
        // coordinates grow upward.
        XCTAssertGreaterThan(frame(view.noisePopUp).minY, frame(view.walkthroughDoneButton).maxY)
        XCTAssertGreaterThan(frame(view.tangledGroupButton).minY, frame(view.walkthroughDoneButton).maxY)
        XCTAssertGreaterThan(frame(view.modeControl).minY, frame(view.fitButton).maxY)
        XCTAssertGreaterThan(frame(view.fitButton).minY, frame(view.graphView.enclosingScrollView ?? view).maxY - 1)
    }

    func testUnavailableControlsStayInTheLoopButCannotTakeFocus() throws {
        let (window, view) = try windowedReview()
        XCTAssertFalse(view.coverageButton.isEnabled, "No coverage yet")
        XCTAssertFalse(view.coverageButton.canBecomeKeyView)
        XCTAssertFalse(view.walkthroughPreviousButton.canBecomeKeyView, "The walkthrough bar is hidden")
        XCTAssertTrue(view.tableView.canBecomeKeyView)
        XCTAssertTrue(view.graphView.canBecomeKeyView)
        // From the triage list, Tab skips what cannot take focus and still reaches the graph.
        XCTAssertTrue(window.makeFirstResponder(view.tableView))
        var visited: [NSResponder] = []
        while let responder = window.firstResponder, !(responder === view.graphView), visited.count < 20 {
            visited.append(responder)
            window.selectNextKeyView(nil)
        }
        XCTAssertTrue(window.firstResponder === view.graphView)
        XCTAssertFalse(visited.contains { $0 === view.coverageButton })
    }

    func testTheZoomButtonsZoomOutAndIn() throws {
        let (_, view) = try windowedReview()
        for (button, identifier, label) in [
            (view.zoomOutButton, "FlowDelta.Review.ZoomOut", "Zoom Out"),
            (view.zoomInButton, "FlowDelta.Review.ZoomIn", "Zoom In")
        ] {
            XCTAssertEqual(button.accessibilityIdentifier(), identifier)
            XCTAssertEqual(button.accessibilityLabel(), label)
            XCTAssertEqual(button.image?.accessibilityDescription, label)
            XCTAssertTrue(button.toolTip?.hasPrefix(label) == true)
        }

        view.zoomToActualSize()
        view.zoomInButton.performClick(nil)
        XCTAssertGreaterThan(view.graphMagnification, 1)
        view.zoomOutButton.performClick(nil)
        view.zoomOutButton.performClick(nil)
        XCTAssertLessThan(view.graphMagnification, 1)
    }

    // MARK: Helpers

    private func windowedReview() throws -> (NSWindow, FlowDeltaReviewView) {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        try view.display(makeShippingReport())
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        // AppKit may rebuild a window's key view loop when it first shows it; the loop checked is the one shown.
        window.orderFront(nil)
        window.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in window.close() }
        return (window, view)
    }

    /// The views from `start` following `nextKeyView` until the chain ends or returns.
    private func chain(from start: NSView) -> [NSView] {
        var views = [start]
        while let next = views.last?.nextKeyView, !views.contains(where: { $0 === next }), views.count < 50 {
            views.append(next)
        }
        return views
    }
}
