import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Reviewers zoom the graph panes between a quarter and twice actual size, fit a whole graph into its pane, and use
/// ⌘+, ⌘− and ⌘0 while the review has focus. Before / After fits both graphs, and selection and the entry reveal work
/// at any magnification.
@MainActor
final class ReviewZoomTests: XCTestCase {
    func testGraphPanesKeepTheirScrollersAndMagnifyBetweenAQuarterAndTwice() {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))

        for scrollView in [view.graphScrollView, view.comparisonGraphScrollView] {
            XCTAssertTrue(scrollView.hasHorizontalScroller)
            XCTAssertTrue(scrollView.hasVerticalScroller)
            XCTAssertFalse(scrollView.autohidesScrollers, "Scrollers stay up even when the graph fits")
            XCTAssertTrue(scrollView.allowsMagnification)
            XCTAssertEqual(scrollView.minMagnification, 0.25)
            XCTAssertEqual(scrollView.maxMagnification, 2)
        }
    }

    func testZoomStepsStopAtTheRangeAndReturnToActualSize() {
        XCTAssertEqual(GraphZoom.step(.zoomIn, from: 1), 1.1)
        XCTAssertEqual(GraphZoom.step(.zoomOut, from: 1), 0.9)
        XCTAssertEqual(GraphZoom.step(.zoomIn, from: 1.05), 1.1, "An in-between magnification goes to the next step")
        XCTAssertEqual(GraphZoom.step(.zoomOut, from: 1.05), 1)
        XCTAssertEqual(GraphZoom.step(.zoomIn, from: 2), 2)
        XCTAssertEqual(GraphZoom.step(.zoomOut, from: 0.25), 0.25)
        XCTAssertEqual(GraphZoom.fit(CGSize(width: 2000, height: 500), in: CGSize(width: 400, height: 400)), 0.2)
        XCTAssertEqual(GraphZoom.fit(CGSize(width: 100, height: 50), in: CGSize(width: 400, height: 400)), 2)
        XCTAssertEqual(GraphZoom.fit(CGSize(width: 800, height: 200), in: CGSize(width: 400, height: 400)), 0.5)
        XCTAssertEqual(GraphZoom.fit(CGSize(width: 100, height: 50), in: CGSize(width: 400, height: 400), upTo: 1), 1)
        XCTAssertNil(GraphZoom.fit(.zero, in: CGSize(width: 400, height: 400)))
        XCTAssertNil(GraphZoom.fit(CGSize(width: 100, height: 50), in: .zero))

        let (_, view) = makeHostedReview()
        for _ in 0 ..< 20 {
            view.zoomIn()
        }
        XCTAssertEqual(view.graphMagnification, 2, accuracy: 0.001)
        for _ in 0 ..< 20 {
            view.zoomOut()
        }
        XCTAssertEqual(view.graphMagnification, 0.25, accuracy: 0.001)
        view.zoomToActualSize()
        XCTAssertEqual(view.graphMagnification, 1, accuracy: 0.001)
    }

    func testFitCanShowADocumentBelowTheManualZoomFloor() {
        let scroll = ReviewGraphScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        scroll.configure(document: NSView(frame: CGRect(x: 0, y: 0, width: 2000, height: 500)))
        scroll.fitDocument()
        XCTAssertLessThan(scroll.magnification, 0.25)
        assertWholeGraphVisible(in: scroll)
        scroll.zoom(to: GraphZoom.step(.zoomIn, from: scroll.magnification))
        XCTAssertEqual(scroll.magnification, 0.25, accuracy: 0.001)
        XCTAssertEqual(scroll.minMagnification, 0.25)
    }

    func testFitShowsTheWholeGraphAndFollowsThePaneUntilTheReviewerZooms() throws {
        let (window, view) = makeHostedReview()
        try view.display(makeShippingReport())
        window.layoutIfNeeded()
        let fit = try XCTUnwrap(view.descendants(of: NSButton.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Fit"
        })

        fit.performClick(nil)

        assertWholeGraphVisible(in: view.graphScrollView)
        let fitted = view.graphMagnification
        XCTAssertLessThan(fitted, 1, "The shipping graph is taller than the pane")
        window.setContentSize(NSSize(width: 1280, height: 1000))
        window.layoutIfNeeded()
        XCTAssertGreaterThan(view.graphMagnification, fitted, "A taller pane refits")
        assertWholeGraphVisible(in: view.graphScrollView)

        view.zoomIn()
        let zoomed = view.graphMagnification
        window.setContentSize(NSSize(width: 1280, height: 820))
        window.layoutIfNeeded()
        XCTAssertEqual(view.graphMagnification, zoomed, accuracy: 0.001, "Zooming ends Fit")
    }

    func testFitEnlargesASmallGraphUpToTwice() throws {
        let (window, view) = makeHostedReview()
        try view.display(makeShippingReport())
        try view.selectTriageRow(XCTUnwrap(view.nonCallableTriageRows.first))
        window.layoutIfNeeded()

        view.zoomToFit()

        XCTAssertEqual(view.graphMagnification, 2, accuracy: 0.001)
    }

    func testShortcutsZoomWhileTheReviewHasFocus() throws {
        let (window, view) = makeHostedReview()
        try view.display(makeShippingReport())
        window.layoutIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(view.graphView))

        XCTAssertTrue(window.performKeyEquivalent(with: Self.commandKey("=", code: 24, window: window)))
        XCTAssertEqual(view.graphMagnification, 1.1, accuracy: 0.001)
        XCTAssertTrue(window.performKeyEquivalent(with: Self.commandKey("+", code: 24, shift: true, window: window)))
        XCTAssertEqual(view.graphMagnification, 1.25, accuracy: 0.001)
        XCTAssertTrue(window.performKeyEquivalent(with: Self.commandKey("-", code: 27, window: window)))
        XCTAssertEqual(view.graphMagnification, 1.1, accuracy: 0.001)
        XCTAssertTrue(window.performKeyEquivalent(with: Self.commandKey("0", code: 29, window: window)))
        XCTAssertEqual(view.graphMagnification, 1, accuracy: 0.001)

        XCTAssertFalse(view.performKeyEquivalent(with: Self.keyEvent("=", code: 24)), "Zoom needs Command")
        XCTAssertTrue(window.makeFirstResponder(view.sourceView.textView))
        XCTAssertTrue(view.performKeyEquivalent(with: Self.commandKey("=", code: 24, window: window)))
        XCTAssertEqual(view.graphMagnification, 1.1, accuracy: 0.001, "Any focus inside the review zooms its graph")

        let outside = NSTextField(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(outside)
        XCTAssertTrue(window.makeFirstResponder(outside))
        XCTAssertFalse(view.performKeyEquivalent(with: Self.commandKey("=", code: 24, window: window)))
        XCTAssertEqual(view.graphMagnification, 1.1, accuracy: 0.001, "Focus elsewhere leaves the keys to the host")
    }

    func testBeforeAfterFitsBothGraphsAndDeltaGetsItsZoomBack() throws {
        let (window, view) = makeHostedReview()
        try view.display(makeShippingReport())
        window.layoutIfNeeded()
        view.zoomIn()
        view.zoomIn()
        XCTAssertEqual(view.graphMagnification, 1.25, accuracy: 0.001)

        view.setPresentation(.beforeAfter)
        window.layoutIfNeeded()

        for scrollView in [view.graphScrollView, view.comparisonGraphScrollView] {
            XCTAssertLessThanOrEqual(scrollView.magnification, 1, "Fitting never enlarges a juxtaposed graph")
            assertWholeGraphVisible(in: scrollView)
        }

        view.setPresentation(.delta)
        window.layoutIfNeeded()
        XCTAssertEqual(view.graphMagnification, 1.25, accuracy: 0.001)
    }

    func testTheEntryRevealAndKeyboardSelectionWorkAtAnyMagnification() throws {
        for steps in [(GraphZoom.Direction.zoomOut, 4), (.zoomIn, 7)] {
            let (window, view) = makeHostedReview()
            try view.display(makeShippingReport())
            window.layoutIfNeeded()
            for _ in 0 ..< steps.1 {
                if steps.0 == .zoomIn {
                    view.zoomIn()
                } else {
                    view.zoomOut()
                }
            }
            let magnification = view.graphMagnification
            XCTAssertNotEqual(magnification, 1, accuracy: 0.001)

            try view.selectTriageRow(XCTUnwrap(view.nonCallableTriageRows.first))
            view.selectTriageRow(0)
            window.layoutIfNeeded()

            let projection = try XCTUnwrap(view.currentProjection)
            let layout = try XCTUnwrap(view.currentLayout)
            let entry = try XCTUnwrap(layout.nodeFrames[projection.graph.entryID])
            let visible = view.graphView.visibleRect
            XCTAssertEqual(view.graphMagnification, magnification, accuracy: 0.001, "Showing a function keeps zoom")
            XCTAssertTrue(visible.contains(entry), "entry \(entry) is outside \(visible) at \(magnification)")

            XCTAssertTrue(window.makeFirstResponder(view.graphView))
            view.graphView.moveSelection(.last)
            let selected = try XCTUnwrap(view.graphView.selectedStableID)
            let frame = try XCTUnwrap(layout.nodeFrames[StableID(rawValue: selected)])
            XCTAssertTrue(view.graphView.visibleRect.contains(frame), "selection \(frame) at \(magnification)")
        }
    }

    private func assertWholeGraphVisible(
        in scrollView: NSScrollView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let document = scrollView.documentView else {
            return XCTFail("No graph", file: file, line: line)
        }
        let visible = scrollView.documentVisibleRect.insetBy(dx: -1, dy: -1)
        XCTAssertTrue(
            visible.contains(document.bounds) || scrollView.magnification <= scrollView.minMagnification + 0.001,
            "\(document.bounds) is not inside \(visible) at \(scrollView.magnification)",
            file: file,
            line: line
        )
    }

    private func makeHostedReview() -> (NSWindow, FlowDeltaReviewView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let view = FlowDeltaReviewView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        view.autoresizingMask = [.width, .height]
        window.contentView = NSView(frame: view.frame)
        window.contentView?.addSubview(view)
        addTeardownBlock { window.close() }
        return (window, view)
    }

    private static func commandKey(
        _ characters: String,
        code: UInt16,
        shift: Bool = false,
        window: NSWindow
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: shift ? [.command, .shift] : [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: code
        ) ?? NSEvent()
    }
}
