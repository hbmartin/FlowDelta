import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The graph bar's controls change their titles without moving the panes: turning Coverage on and choosing a path
/// leave the split views' dividers and the triage list's width where they were. The Paths pop-up shows plain text,
/// cut in the middle to its width, with the whole title in its tooltip and accessibility value.
@MainActor
final class ReviewGraphBarLayoutTests: XCTestCase {
    func testCoverageAndAPathLeaveThePanesWhereTheyWere() throws {
        for width in [CGFloat(1280), 1100, 1600] {
            let (view, report) = try makeReview(width: width)
            let before = paneFrames(in: view)

            view.setCoverage(FlowCoverageReport(report: report, coverage: Self.coverage))
            view.coverageButton.performClick(nil)
            view.setPathReport(FlowPathDeltaReport(report: report))
            choosePath(at: 2, in: view)
            view.layoutSubtreeIfNeeded()

            XCTAssertTrue(view.coverageButton.title.contains("untested"), view.coverageButton.title)
            XCTAssertEqual(view.pathsPopUp.indexOfSelectedItem, 2)
            XCTAssertEqual(paneFrames(in: view), before, "At \(width) wide")

            choosePath(at: 0, in: view)
            view.coverageButton.performClick(nil)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(paneFrames(in: view), before, "At \(width) wide, after turning both off")
        }
    }

    func testThePathsPopUpKeepsItsWidthAndCutsLongTitlesInTheMiddle() throws {
        let (view, report) = try makeReview(width: 1280)
        let emptyWidth = view.pathsPopUp.frame.width
        view.setPathReport(FlowPathDeltaReport(report: report))
        let long = try XCTUnwrap(
            view.pathsPopUp.itemArray.firstIndex { $0.title.contains("…") },
            "\(view.pathsPopUp.itemTitles)"
        )
        choosePath(at: long, in: view)
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(view.pathsPopUp.frame.width, emptyWidth, "The pop-up's width is fixed")
        XCTAssertEqual((view.pathsPopUp.cell as? NSPopUpButtonCell)?.lineBreakMode, .byTruncatingMiddle)
        let change = try XCTUnwrap(view.highlightedPathChange)
        let title = ReviewPathText.fullTitle(for: change)
        XCTAssertGreaterThan(title.count, ReviewPathText.lineLimit, "The menu item's title is cut")
        let terminal = FlowPathRouteText.routeParts(of: change, style: .plain).terminal
        XCTAssertTrue(view.pathsPopUp.titleOfSelectedItem?.hasSuffix(terminal) == true)
        XCTAssertEqual(
            view.pathsPopUp.toolTip?.contains(ReviewPathText.route(of: change)),
            true,
            "The tooltip holds the whole route: \(view.pathsPopUp.toolTip ?? "")"
        )
        XCTAssertEqual(view.pathsPopUp.accessibilityValue() as? String, title)

        choosePath(at: 0, in: view)
        XCTAssertEqual(view.pathsPopUp.accessibilityValue() as? String, "Paths")
    }

    /// Two titles too long for the pop-up that differ only at their ends draw differently, so the drawn title keeps
    /// its end; cut at the tail, both would draw the same.
    func testThePathsPopUpDrawsTheEndOfALongTitle() throws {
        let (view, report) = try makeReview(width: 1280)
        view.setPathReport(FlowPathDeltaReport(report: report))
        choosePath(at: 2, in: view)
        view.layoutSubtreeIfNeeded()
        let item = try XCTUnwrap(view.pathsPopUp.selectedItem)
        let start = "± guard !items.isEmpty passes → for items done → if priority false → "

        let drawn = try ["return total", "return 0"].map { end in
            item.title = start + end
            view.pathsPopUp.synchronizeTitleAndSelectedItem()
            XCTAssertGreaterThan(
                view.pathsPopUp.attributedTitle.size().width,
                view.pathsPopUp.frame.width,
                "The title is too long for the pop-up"
            )
            return try image(of: view.pathsPopUp)
        }

        XCTAssertNotEqual(drawn[0], drawn[1], "The pop-up draws the end of its title")
    }

    func testThePathsMenuShowsPlainTextWithoutCodeSpans() throws {
        let (view, report) = try makeReview(width: 1280)
        view.setPathReport(FlowPathDeltaReport(report: report))

        XCTAssertEqual(view.pathsPopUp.itemTitles[2], "+ guard !items.isEmpty else → return 0")
        for item in view.pathsPopUp.itemArray.dropFirst(2) where !item.isSeparatorItem {
            XCTAssertFalse(item.title.contains("`"), item.title)
            XCTAssertFalse(item.toolTip?.contains("`") ?? false, item.toolTip ?? "")
        }
        choosePath(at: 2, in: view)
        XCTAssertFalse(view.pathsPopUp.toolTip?.contains("`") ?? true, view.pathsPopUp.toolTip ?? "")
    }

    func testACompactStraightRouteKeepsItsCurrentReturnWithoutItsPreviousEnding() {
        let node = StableID(rawValue: "return")
        let old = StableID(rawValue: "throw")
        let change = FlowPathChange(
            id: StableID(rawValue: "route"),
            kind: .retargeted,
            signature: FlowPathSignature(start: StableID(rawValue: "entry"), decisions: []),
            steps: [
                FlowPathStep(nodeID: node, label: "return current", state: .added, presence: .new),
                FlowPathStep(
                    nodeID: old,
                    label: "throw Failure(\(String(repeating: "parameter, ", count: 16)))",
                    state: .removed,
                    presence: .old
                )
            ],
            terminal: FlowPathTerminal(kind: .exit, lastStatementID: node),
            oldTerminal: FlowPathTerminal(kind: .errorExit, lastStatementID: old)
        )
        XCTAssertEqual(ReviewPathText.title(for: change), "~ return current")
        XCTAssertTrue(ReviewPathText.fullTitle(for: change).contains("(was throw Failure"))
    }

    // MARK: Helpers

    private static let coverage = CoverageData(files: [FileCoverage(
        path: "Sources/Checkout/Shipping.swift",
        lines: (0 ..< 19).map { LineCoverage(line: $0, hits: [1, 10].contains($0) ? 0 : 1) }
    )])

    private func makeReview(width: CGFloat) throws -> (FlowDeltaReviewView, RevisionFlowDeltaReport) {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: width, height: 820))
        view.reducesMotionOverride = true
        let report = try makeShippingReport()
        view.display(report)
        view.layoutSubtreeIfNeeded()
        return (view, report)
    }

    /// The frames of the triage list, the detail pane, the graph pane and the source pane.
    private func paneFrames(in view: FlowDeltaReviewView) -> [CGRect] {
        (view.mainSplit.arrangedSubviews + view.detailSplit.arrangedSubviews).map(\.frame)
    }

    /// The pixels `view` draws.
    private func image(of view: NSView) throws -> Data {
        let representation = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: representation)
        return try XCTUnwrap(representation.bitmapData.map {
            Data(bytes: $0, count: representation.bytesPerRow * representation.pixelsHigh)
        })
    }

    private func choosePath(at index: Int, in view: FlowDeltaReviewView) {
        view.pathsPopUp.selectItem(at: index)
        view.pathsPopUp.sendAction(view.pathsPopUp.action, to: view.pathsPopUp.target)
    }
}
