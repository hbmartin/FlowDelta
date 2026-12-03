import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Coverage from the host enables the Coverage toggle, which counts the report's untested changes; while it is on,
/// Delta badges untested changed nodes and the source gutter marks their lines.
@MainActor
final class ReviewCoverageOverlayTests: XCTestCase {
    func testSetCoverageEnablesTheToggleAndCountsUntestedChanges() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        let report = try makeShippingReport()
        view.display(report)
        recorder.events = []
        XCTAssertFalse(view.coverageButton.isEnabled)
        XCTAssertEqual(view.coverageButton.title, "Coverage")

        let coverage = makeCoverage(for: report)
        view.setCoverage(coverage)

        XCTAssertTrue(view.coverageButton.isEnabled)
        XCTAssertEqual(view.coverageButton.state, .off, "Coverage enables the toggle without turning it on")
        XCTAssertNil(view.state.showsCoverage)
        XCTAssertGreaterThan(coverage.untestedChanges.count, 0)
        XCTAssertEqual(view.coverageButton.title, "Coverage (\(coverage.untestedChanges.count) untested)")
        XCTAssertEqual(
            view.coverageButton.accessibilityHelp(),
            "\(coverage.untestedChanges.count) of \(coverage.changedNodeCount) changed nodes are untested or partly tested."
        )
        XCTAssertEqual(recorder.events, [], "Coverage is no state change and no preference")

        view.setCoverage(nil)
        XCTAssertFalse(view.coverageButton.isEnabled)
        XCTAssertEqual(view.coverageButton.title, "Coverage")
        XCTAssertNil(view.overlays.coverage)
    }

    func testCoverageBadgesAppearOnlyWhileCoverageIsOn() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)
        let coverage = makeCoverage(for: report)
        let function = try XCTUnwrap(coverage.functions.first { $0.id == view.currentFunction?.id })
        let untested = function.nodes.filter(\.status.isUntested).map(\.id.rawValue)
        XCTAssertFalse(untested.isEmpty)

        view.setCoverage(coverage)
        XCTAssertEqual(badgedNodes(in: view), [], "Off until the reviewer turns it on")

        view.coverageButton.performClick(nil)
        XCTAssertEqual(view.state.showsCoverage, true)
        let projection = try XCTUnwrap(view.currentProjection)
        let decorations = view.decorations(for: projection)
        for node in function.nodes {
            XCTAssertEqual(decorations[node.id]?.coverage, node.status, node.label)
        }
        let changed = Set(untested.filter { id in
            [.added, .modified, .affected].contains(projection.states[StableID(rawValue: id)])
        })
        XCTAssertFalse(changed.isEmpty)
        XCTAssertEqual(badgedNodes(in: view), changed)

        view.coverageButton.performClick(nil)
        XCTAssertEqual(badgedNodes(in: view), [])
    }

    func testCoverageOfAnotherRangeIsIgnored() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)
        let coverage = makeCoverage(for: report)
        let stale = FlowCoverageReport(
            base: RevisionIdentity("older"),
            target: coverage.target,
            functions: coverage.functions
        )

        view.setCoverage(stale)
        view.setShowsCoverage(true)

        XCTAssertFalse(view.coverageButton.isEnabled)
        XCTAssertEqual(view.coverageButton.title, "Coverage")
        XCTAssertEqual(badgedNodes(in: view), [])
        XCTAssertFalse(view.sourceView.displayedMarks?.marks.contains { $0.kind == .untested } ?? false)
    }

    func testCoverageMarksUntestedLinesInTheGutterWhileItIsOn() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)
        let coverage = makeCoverage(for: report)
        view.setCoverage(coverage)
        XCTAssertEqual(view.sourceView.displayedMarks?.side, .target)
        XCTAssertFalse(try XCTUnwrap(view.sourceView.displayedMarks).marks.contains { $0.kind == .untested })

        view.setShowsCoverage(true)

        let marks = try XCTUnwrap(view.sourceView.displayedMarks)
        let untestedLines = Set(marks.marks.filter { $0.kind == .untested }.map(\.line))
        XCTAssertTrue(untestedLines.contains(1), "The added guard on line 2 never ran")
        XCTAssertFalse(untestedLines.contains(2), "`var total = 0` ran and did not change")

        view.setShowsCoverage(false)
        XCTAssertFalse(try XCTUnwrap(view.sourceView.displayedMarks).marks.contains { $0.kind == .untested })
    }

    func testTheGraphBarFitsTheUntestedCountInANarrowPane() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = FlowDeltaReviewView(frame: NSRect(x: 0, y: 0, width: 860, height: 600))
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        let report = try makeShippingReport()
        view.display(report)
        view.setCoverage(makeCoverage(for: report))
        view.setPathReport(FlowPathDeltaReport(report: report))
        view.pathsPopUp.selectItem(at: 4)
        view.pathsPopUp.sendAction(view.pathsPopUp.action, to: view.pathsPopUp.target)
        window.layoutIfNeeded()

        let pane = view.graphHostSplit.convert(view.graphHostSplit.bounds, to: view)
        for control in [view.collapseUnchangedButton, view.pathsPopUp, view.coverageButton, view.fitButton] {
            let frame = control.convert(control.bounds, to: view)
            XCTAssertFalse(frame.isEmpty, "\(control.accessibilityIdentifier()) has no size")
            XCTAssertGreaterThanOrEqual(frame.minX, pane.minX - 0.5, control.accessibilityIdentifier())
            XCTAssertLessThanOrEqual(frame.maxX, pane.maxX + 0.5, control.accessibilityIdentifier())
        }
    }

    // MARK: Helpers

    /// Coverage of the shipping report's target in which the added guard (line 2) and the priority surcharge
    /// (line 11) never ran and every other line ran once.
    private func makeCoverage(for report: RevisionFlowDeltaReport) -> FlowCoverageReport {
        let missed: Set = [1, 10]
        let lines = (0 ..< 19).map { LineCoverage(line: $0, hits: missed.contains($0) ? 0 : 1) }
        return FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(path: "Sources/Checkout/Shipping.swift", lines: lines)])
        )
    }

    /// The nodes of the Delta graph drawn with an untested or partly tested badge.
    private func badgedNodes(in view: FlowDeltaReviewView) -> Set<String> {
        Set(view.renderedGraphNodeStableIDs.filter { id in
            let texts = view.graphView.nodeView(withStableID: id)?.badgeTexts ?? []
            return texts.contains(FlowStateCue.Badge.untested.text) || texts
                .contains(FlowStateCue.Badge.partlyTested.text)
        })
    }
}
