import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The graph gets the room: it starts with about 62% of the detail pane and takes the width a growing window adds,
/// while the triage list and the source pane keep theirs. The detail chrome draws in system colors.
@MainActor
final class ReviewPaneLayoutTests: XCTestCase {
    func testTheGraphStartsWithAboutSixtyTwoPercentOfTheDetailPane() throws {
        let (window, view) = makeHostedReview(width: 1280, height: 820)
        try view.display(makeShippingReport())
        window.layoutIfNeeded()

        XCTAssertEqual(graphShare(of: view), 0.62, accuracy: 0.01)
        XCTAssertEqual(triageWidth(of: view), 300, accuracy: 1)
    }

    func testAReviewLaidOutWithoutAWindowStartsWithTheSameShare() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(graphShare(of: view), 0.62, accuracy: 0.01)
    }

    func testTheGraphTakesTheWidthAGrowingWindowAdds() throws {
        let (window, view) = makeHostedReview(width: 1280, height: 820)
        try view.display(makeShippingReport())
        window.layoutIfNeeded()
        let triage = triageWidth(of: view)
        let source = view.sourceView.frame.width
        let graph = view.graphScrollView.frame.width

        window.setContentSize(NSSize(width: 1600, height: 820))
        window.layoutIfNeeded()

        XCTAssertEqual(triageWidth(of: view), triage, accuracy: 1)
        XCTAssertEqual(view.sourceView.frame.width, source, accuracy: 1)
        XCTAssertEqual(view.graphScrollView.frame.width, graph + 320, accuracy: 2)

        window.setContentSize(NSSize(width: 1180, height: 820))
        window.layoutIfNeeded()
        XCTAssertEqual(view.sourceView.frame.width, source, accuracy: 1)
        XCTAssertEqual(view.graphScrollView.frame.width, graph - 100, accuracy: 2)
    }

    func testADividerTheReviewerMovedStaysWhereTheyPutIt() throws {
        let (window, view) = makeHostedReview(width: 1280, height: 820)
        try view.display(makeShippingReport())
        window.layoutIfNeeded()

        view.detailSplit.setPosition(500, ofDividerAt: 0)
        window.layoutIfNeeded()
        let source = view.sourceView.frame.width
        XCTAssertEqual(view.graphScrollView.frame.width, 500, accuracy: 1)

        try view.display(makeShippingReport())
        view.setPresentation(.beforeAfter)
        view.setPresentation(.delta)
        window.setContentSize(NSSize(width: 1400, height: 820))
        window.layoutIfNeeded()

        XCTAssertEqual(view.sourceView.frame.width, source, accuracy: 1, "The source pane keeps the moved width")
        XCTAssertEqual(view.graphScrollView.frame.width, 620, accuracy: 2)
    }

    func testBeforeAfterSplitsTheGraphPaneEvenly() throws {
        let (window, view) = makeHostedReview(width: 1280, height: 820)
        try view.display(makeShippingReport())
        window.layoutIfNeeded()
        let pane = view.graphHostSplit.frame.width

        view.setPresentation(.beforeAfter)
        window.layoutIfNeeded()

        XCTAssertTrue(view.comparisonGraphIsVisible)
        XCTAssertEqual(view.graphHostSplit.frame.width, pane, accuracy: 1, "Before / After keeps the graph pane")
        let before = view.graphScrollView.frame.width
        let after = view.comparisonGraphScrollView.frame.width
        XCTAssertGreaterThan(before, 200)
        XCTAssertEqual(before, after, accuracy: 1)

        view.setPresentation(.delta)
        window.layoutIfNeeded()
        XCTAssertEqual(view.graphScrollView.frame.width, pane, accuracy: 1)
    }

    func testTheDetailChromeDrawsInSystemColorsForEitherAppearance() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
            view.appearance = NSAppearance(named: name)
            try view.display(makeShippingReport())
            view.layoutSubtreeIfNeeded()
            let bar = try XCTUnwrap(view.fitButton.superview?.superview)

            // The bar's controls fill its middle, so it is sampled between its leading and trailing controls.
            let gap = (view.coverageButton.frame.maxX + view.zoomOutButton.frame.minX) / 2
            let barGap = view.coverageButton.superview.map { bar.convert(NSPoint(x: gap, y: 0), from: $0).x }
            for (chrome, x) in [(view.detailHeader, nil), (bar, barGap)] {
                let drawn = try XCTUnwrap(centerColor(of: chrome, atX: x))
                let expected = try XCTUnwrap(Self.windowBackground(in: name))
                XCTAssertEqual(drawn.redComponent, expected.redComponent, accuracy: 0.02, "\(name.rawValue)")
                XCTAssertEqual(drawn.greenComponent, expected.greenComponent, accuracy: 0.02, "\(name.rawValue)")
                XCTAssertEqual(drawn.blueComponent, expected.blueComponent, accuracy: 0.02, "\(name.rawValue)")
            }
        }
    }

    /// The color drawn at the view's middle, or at `x` halfway down it.
    private func centerColor(of view: NSView, atX x: CGFloat? = nil) -> NSColor? {
        let area = CGRect(x: (x ?? view.bounds.midX) - 2, y: view.bounds.midY - 2, width: 4, height: 4)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        return bitmap.colorAt(x: Int(area.midX * scale), y: Int(area.midY * scale))?.usingColorSpace(.sRGB)
    }

    private static func windowBackground(in name: NSAppearance.Name) -> NSColor? {
        var color: NSColor?
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            color = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)
        }
        return color
    }

    /// The graph's share of the width the graph and source panes divide.
    private func graphShare(of view: FlowDeltaReviewView) -> CGFloat {
        let graph = view.graphHostSplit.frame.width
        return graph / (graph + view.sourceView.frame.width)
    }

    private func triageWidth(of view: FlowDeltaReviewView) -> CGFloat {
        view.tableView.enclosingScrollView?.frame.width ?? 0
    }

    private func makeHostedReview(width: CGFloat, height: CGFloat) -> (NSWindow, FlowDeltaReviewView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let view = FlowDeltaReviewView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        addTeardownBlock { window.close() }
        return (window, view)
    }
}
