import AppKit
import FlowDeltaAnalysis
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

    /// Coverage that names none of the changed files leaves every change unknown, which the toggle says rather than
    /// reading as nothing untested.
    func testTheToggleCountsChangesWhoseCoverageIsUnknown() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)
        let coverage = FlowCoverageReport(report: report, coverage: CoverageData(files: []))
        view.setCoverage(coverage)

        let counts = try XCTUnwrap(view.coverageCounts)
        XCTAssertEqual(counts.untested, 0)
        XCTAssertGreaterThan(counts.unknown, 0)
        XCTAssertEqual(counts.unknown, coverage.count(of: .unknown))
        XCTAssertEqual(view.coverageButton.title, "Coverage (0 untested, \(counts.unknown) unknown)")
        XCTAssertEqual(
            view.coverageButton.accessibilityHelp(),
            "0 of \(counts.changed) changed nodes are untested or partly tested. \(counts.unknown) have unknown coverage."
        )

        view.setCoverage(makeCoverage(for: report))
        XCTAssertEqual(view.coverageCounts?.unknown, 0)
        XCTAssertFalse(view.coverageButton.title.contains("unknown"), "Complete coverage keeps the short title")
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

    func testCoverageOfFunctionsSharingAnIDMarksEach() throws {
        let report = try makeOverloadReport()
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(report)
        let lines = (0 ..< 12).map { LineCoverage(line: $0, hits: 0) }
        let coverage = FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(path: overloadFixturePath, lines: lines)])
        )
        XCTAssertEqual(coverage.functions.count, 2)
        XCTAssertEqual(Set(coverage.functions.map(\.id)).count, 1, "The overloads share a function-delta ID")
        view.setCoverage(coverage)
        view.setShowsCoverage(true)

        for row in overloadRows(in: view) {
            view.selectTriageRow(row)
            let function = try XCTUnwrap(view.currentFunction)
            let badged = badgedNodes(in: view)
            XCTAssertFalse(badged.isEmpty, function.displayName)
            XCTAssertTrue(badged.isSubset(of: Set(function.nodes.map(\.id.rawValue))), function.displayName)
            let marks = try XCTUnwrap(view.sourceView.displayedMarks)
            let ownLines = Set(function.nodes.compactMap { $0.new?.sourceRanges.first?.start.line })
            let untested = Set(marks.marks.filter { $0.kind == .untested }.map(\.line))
            XCTAssertFalse(untested.isDisjoint(with: ownLines), function.displayName)
        }
    }

    func testTheUntestedCountAndMarksFollowTheNoisePolicy() throws {
        let report = try makeFormattingReport()
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(report)
        let lines = (0 ..< 4).map { LineCoverage(line: $0, hits: 0) }
        let coverage = FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(path: "Sources/Price.swift", lines: lines)])
        )
        view.setCoverage(coverage)
        view.setShowsCoverage(true)
        let all = try XCTUnwrap(view.coverageCounts)
        XCTAssertEqual(all.untested, coverage.untestedChanges.count, "Every line of the function is uncovered")
        XCTAssertEqual(view.coverageButton.title, "Coverage (\(all.untested) untested)")
        let untestedLines = {
            Set(view.sourceView.displayedMarks?.marks.filter { $0.kind == .untested }.map(\.line) ?? [])
        }
        XCTAssertTrue(untestedLines().contains(1), "`let y = x + 1` changed only its formatting")

        view.setNoise(.hideFormatting)

        let shown = try XCTUnwrap(view.coverageCounts)
        XCTAssertEqual(shown.untested, all.untested - 1)
        XCTAssertEqual(shown.changed, all.changed - 1)
        XCTAssertEqual(view.coverageButton.title, "Coverage (\(shown.untested) untested)")
        XCTAssertFalse(untestedLines().contains(1), "Delta badges no hidden change, so the gutter marks none")
        XCTAssertTrue(untestedLines().contains(2))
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

    /// A review of `price`, whose first statement changed only its formatting and whose return changed.
    private func makeFormattingReport() throws -> RevisionFlowDeltaReport {
        let old = "func price(_ x: Int) -> Int {\n    let y = x+1\n    return y * 2\n}\n"
        let new = "func price(_ x: Int) -> Int {\n    let y = x + 1\n    return y * 3\n}\n"
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [FileComparison(
                old: SourceSnapshot(path: "Sources/Price.swift", revision: base, language: .swift, text: old),
                new: SourceSnapshot(path: "Sources/Price.swift", revision: target, language: .swift, text: new)
            )]
        ))
    }

    /// The nodes of the Delta graph drawn with an untested or partly tested badge.
    private func badgedNodes(in view: FlowDeltaReviewView) -> Set<String> {
        Set(view.currentGraphNodeStableIDs.filter { id in
            let texts = view.graphView.nodeView(withStableID: id)?.badgeTexts ?? []
            return texts.contains(FlowStateCue.Badge.untested.text) || texts
                .contains(FlowStateCue.Badge.partlyTested.text)
        })
    }
}
