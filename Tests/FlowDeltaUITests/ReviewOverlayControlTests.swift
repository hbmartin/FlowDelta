import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Collapse Unchanged, Paths and Coverage sit in the graph pane's bar. Each toggles its overlay, redraws Delta, reports
/// the preference a reviewer chose, and is restored by the host from saved state.
@MainActor
final class ReviewOverlayControlTests: XCTestCase {
    func testTheOverlayControlsStartOffInTheGraphBar() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())

        let collapse = try control(NSButton.self, "FlowDelta.Review.CollapseUnchanged", in: view)
        let paths = try control(NSPopUpButton.self, "FlowDelta.Review.Paths", in: view)
        let coverage = try control(NSButton.self, "FlowDelta.Review.Coverage", in: view)
        XCTAssertTrue(collapse === view.collapseUnchangedButton)
        XCTAssertTrue(paths === view.pathsPopUp)
        XCTAssertTrue(coverage === view.coverageButton)

        XCTAssertEqual(collapse.state, .off)
        XCTAssertTrue(collapse.isEnabled)
        XCTAssertEqual(coverage.state, .off)
        XCTAssertFalse(coverage.isEnabled, "Coverage needs coverage data")
        XCTAssertFalse(paths.isEnabled, "Paths waits for the paths overlay")
        XCTAssertEqual(paths.accessibilityLabel(), "Paths")
        for control in [collapse, paths, coverage] {
            XCTAssertNotNil(control.toolTip)
        }
    }

    func testCollapseUnchangedRedrawsDeltaKeepingTheSliceAndReportsThePreference() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        view.setSlice(.forward)
        let emphasized = view.emphasizedGraphNodeStableIDs
        recorder.events = []

        view.collapseUnchangedButton.performClick(nil)

        XCTAssertTrue(view.overlays.collapsesUnchanged)
        XCTAssertEqual(view.state.collapsesUnchanged, true)
        XCTAssertEqual(view.state.selectedNodeStableID, node, "Redrawing keeps the selection")
        XCTAssertEqual(view.state.slice, .forward)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs, emphasized)
        XCTAssertEqual(recorder.events.last, .preference(.collapseUnchanged(true)))
        XCTAssertEqual(recorder.events.compactMap(\.userState).last?.collapsesUnchanged, true)

        view.collapseUnchangedButton.performClick(nil)
        XCTAssertFalse(view.overlays.collapsesUnchanged)
        XCTAssertNil(view.state.collapsesUnchanged)
        XCTAssertEqual(recorder.preferences, [.collapseUnchanged(true), .collapseUnchanged(false)])
    }

    func testEachOverlayToggleRedrawsDeltaButLeavesOtherPresentationsAlone() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)
        view.overlays.coverage = FlowCoverageReport(base: report.base, target: report.target, functions: [])
        view.updateOverlayControls()
        let node = try XCTUnwrap(view.currentGraphNodeStableIDs.first)
        let toggles: [() -> Void] = [
            { view.collapseUnchangedButton.performClick(nil) },
            { view.coverageButton.performClick(nil) },
            { view.setCollapsesUnchanged(false) },
            { view.setShowsCoverage(false) }
        ]

        for toggle in toggles {
            let stale = view.placeholderGraph("Stale")
            view.graphView.display(graph: stale, layout: view.layoutEngine.layout(graph: stale))
            XCTAssertFalse(view.graphView.containsNode(withStableID: node))
            toggle()
            XCTAssertTrue(view.graphView.containsNode(withStableID: node), "The toggle redraws Delta")
        }

        view.setPresentation(.beforeAfter)
        let comparison = view.comparisonGraphView.renderedStableIDs
        view.collapseUnchangedButton.performClick(nil)
        XCTAssertTrue(view.comparisonGraphIsVisible)
        XCTAssertEqual(view.comparisonGraphView.renderedStableIDs, comparison)
        XCTAssertEqual(view.state.collapsesUnchanged, true, "Delta collapses when the reviewer returns to it")
    }

    func testCoverageTurnsOnOnlyWithCoverageAndReportsThePreference() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        let report = try makeShippingReport()
        view.display(report)

        view.overlays.coverage = FlowCoverageReport(base: report.base, target: report.target, functions: [])
        view.updateOverlayControls()
        XCTAssertTrue(view.coverageButton.isEnabled)
        recorder.events = []

        view.coverageButton.performClick(nil)

        XCTAssertTrue(view.overlays.showsCoverage)
        XCTAssertEqual(view.state.showsCoverage, true)
        XCTAssertEqual(view.coverageButton.state, .on)
        XCTAssertEqual(recorder.preferences, [.showCoverage(true)])
        XCTAssertEqual(recorder.events.compactMap(\.userState).last?.showsCoverage, true)

        view.coverageButton.performClick(nil)
        XCTAssertNil(view.state.showsCoverage)
        XCTAssertEqual(recorder.preferences, [.showCoverage(true), .showCoverage(false)])
    }

    func testHostSettersChangeTheOverlaysAndReportOnceWithoutAPreference() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        recorder.events = []

        view.setCollapsesUnchanged(true)
        view.setCollapsesUnchanged(true)
        view.setShowsCoverage(true)

        XCTAssertEqual(view.collapseUnchangedButton.state, .on)
        XCTAssertEqual(view.coverageButton.state, .on, "The saved choice shows even before coverage arrives")
        XCTAssertFalse(view.coverageButton.isEnabled)
        XCTAssertEqual(recorder.preferences, [])
        let collapsed = FlowReviewState(selectedFunctionName: view.state.selectedFunctionName, collapsesUnchanged: true)
        XCTAssertEqual(recorder.events, [.state(collapsed, .host), .state(view.state, .host)])
        XCTAssertEqual(view.state.showsCoverage, true)
    }

    func testSavedOverlayStateRestoresThroughTheHostSetters() throws {
        let saved = try {
            let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
            try view.display(makeShippingReport())
            view.setCollapsesUnchanged(true)
            view.setShowsCoverage(true)
            return try JSONEncoder().encode(view.state)
        }()
        let state = try JSONDecoder().decode(FlowReviewState.self, from: saved)

        let restored = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try restored.display(makeShippingReport())
        restored.setCollapsesUnchanged(state.collapsesUnchanged ?? false)
        restored.setShowsCoverage(state.showsCoverage ?? false)

        XCTAssertEqual(restored.state, state)
        XCTAssertEqual(restored.collapseUnchangedButton.state, .on)
        XCTAssertEqual(restored.coverageButton.state, .on)

        restored.setCollapsesUnchanged(FlowReviewState().collapsesUnchanged ?? false)
        restored.setShowsCoverage(FlowReviewState().showsCoverage ?? false)
        XCTAssertNil(restored.state.collapsesUnchanged, "State saved before 0.4 turns the overlays off")
        XCTAssertNil(restored.state.showsCoverage)
        XCTAssertEqual(restored.collapseUnchangedButton.state, .off)
    }

    func testThePathsPopUpStaysAnEmptyDisabledHook() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())

        view.reloadPathsMenu()

        XCTAssertFalse(view.pathsPopUp.isEnabled)
        XCTAssertEqual(view.pathsPopUp.itemTitles, ["Paths"])
        XCTAssertNil(view.state.highlightedPathID)
    }

    func testTheGraphBarFitsANarrowGraphPane() throws {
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
        try view.display(makeShippingReport())
        window.layoutIfNeeded()

        let pane = view.graphHostSplit.convert(view.graphHostSplit.bounds, to: view)
        for control in [view.collapseUnchangedButton, view.pathsPopUp, view.coverageButton, view.fitButton] {
            let frame = control.convert(control.bounds, to: view)
            XCTAssertFalse(frame.isEmpty, "\(control.accessibilityIdentifier()) has no size")
            XCTAssertGreaterThanOrEqual(frame.minX, pane.minX - 0.5, control.accessibilityIdentifier())
            XCTAssertLessThanOrEqual(frame.maxX, pane.maxX + 0.5, control.accessibilityIdentifier())
        }
    }

    private func control<Control: NSView>(
        _ type: Control.Type,
        _ identifier: String,
        in view: NSView
    ) throws -> Control {
        try XCTUnwrap(view.descendants(of: type).first { $0.accessibilityIdentifier() == identifier }, identifier)
    }
}

private extension ReviewStateRecorder.Event {
    var userState: FlowReviewState? {
        if case let .state(state, .user) = self {
            state
        } else {
            nil
        }
    }
}
