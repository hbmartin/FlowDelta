import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// `hasCoverage` says whether the host's coverage covers the displayed report, and the delegate hears of each change
/// once the view has finished it, after the change's state callback.
@MainActor
final class ReviewCoverageAvailabilityTests: XCTestCase {
    func testSetCoverageReportsEachChangeInAvailabilityOnce() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = AvailabilityRecorder()
        view.delegate = recorder
        let report = try makeShippingReport()
        view.display(report)
        XCTAssertFalse(view.hasCoverage)
        XCTAssertEqual(recorder.events, [.state(.host)], "A review starts without coverage, which is not a change")
        recorder.events = []

        let coverage = makeCoverage(for: report)
        view.setCoverage(coverage)
        XCTAssertTrue(view.hasCoverage)
        XCTAssertEqual(recorder.events, [.availability(true)])
        view.setCoverage(coverage)
        view.setCoverage(FlowCoverageReport(base: report.base, target: report.target, functions: []))
        view.setShowsCoverage(true)
        XCTAssertEqual(recorder.events, [.availability(true), .state(.host)], "Coverage stayed available")

        view.setCoverage(nil)
        XCTAssertFalse(view.hasCoverage)
        view.setCoverage(nil)
        view.setCoverage(FlowCoverageReport(base: RevisionIdentity("older"), target: report.target, functions: []))
        XCTAssertFalse(view.hasCoverage, "Coverage of another revision range does not count")
        XCTAssertEqual(recorder.events, [.availability(true), .state(.host), .availability(false)])
        XCTAssertEqual(recorder.toggles.map(\.enabled), [true, false])
        XCTAssertEqual(
            recorder.toggles.map(\.title),
            ["Coverage (\(coverage.untestedChanges.count) untested)", "Coverage"],
            "The toggle is up to date when the delegate hears"
        )
    }

    func testDisplayingAnotherRangeDropsAvailabilityAfterTheStateCallback() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = AvailabilityRecorder()
        view.delegate = recorder
        let report = try makeShippingReport()
        view.display(report)
        view.setCoverage(makeCoverage(for: report))
        let other = RevisionFlowDeltaReport(
            base: RevisionIdentity("older"),
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics
        )
        let node = try XCTUnwrap(view.currentGraphNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        recorder.events = []

        view.display(other)
        XCTAssertFalse(view.hasCoverage)
        XCTAssertFalse(view.coverageButton.isEnabled)
        XCTAssertEqual(recorder.events, [.state(.host), .availability(false)])

        view.display(other)
        XCTAssertEqual(recorder.events, [.state(.host), .availability(false)], "Still no coverage")

        view.display(report)
        XCTAssertTrue(view.hasCoverage, "The coverage stays with the review and covers its range again")
        XCTAssertEqual(recorder.events, [.state(.host), .availability(false), .availability(true)])
        XCTAssertEqual(recorder.toggles.map(\.enabled), [true, false, true])
    }

    func testCoverageSetFromTheStateCallbackIsReportedOnce() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = AvailabilityRecorder()
        view.delegate = recorder
        let report = try makeShippingReport()
        let coverage = makeCoverage(for: report)
        recorder.onState = { view in
            guard !view.hasCoverage else { return }
            view.setCoverage(coverage)
        }

        view.display(report)

        XCTAssertTrue(view.hasCoverage)
        XCTAssertEqual(recorder.events, [.state(.host), .availability(true)])
        recorder.events = []
        recorder.onState = nil
        view.setCoverage(coverage)
        XCTAssertEqual(recorder.events, [])
    }

    /// The delegate hears net changes only: coverage that the state callback sets for a newly displayed range makes
    /// it available again before the view reports availability, so the delegate hears of no change, although
    /// `hasCoverage` was false during the callback.
    func testCoverageRestoredFromTheStateCallbackIsNoChange() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = AvailabilityRecorder()
        view.delegate = recorder
        let report = try makeShippingReport()
        view.display(report)
        view.setCoverage(makeCoverage(for: report))
        let other = RevisionFlowDeltaReport(
            base: RevisionIdentity("older"),
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics
        )
        let otherCoverage = makeCoverage(for: other)
        let node = try XCTUnwrap(view.currentGraphNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        var availabilityInCallback: [Bool] = []
        recorder.onState = { view in
            availabilityInCallback.append(view.hasCoverage)
            view.setCoverage(otherCoverage)
        }
        recorder.events = []
        recorder.toggles = []

        view.display(other)

        XCTAssertEqual(availabilityInCallback, [false], "The callback saw the new range without coverage")
        XCTAssertTrue(view.hasCoverage)
        XCTAssertTrue(view.coverageButton.isEnabled)
        XCTAssertEqual(recorder.events, [.state(.host)], "Coverage was available before and after the change")
        XCTAssertTrue(view.lastReportedCoverageAvailability)
    }

    func testADelegateCanLeaveTheAvailabilityCallbackOut() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let delegate = StateOnlyDelegate()
        view.delegate = delegate
        let report = try makeShippingReport()
        view.display(report)
        view.setCoverage(makeCoverage(for: report))
        XCTAssertTrue(view.hasCoverage)
        XCTAssertTrue(view.lastReportedCoverageAvailability)
        XCTAssertEqual(delegate.states, 1)

        view.delegate = nil
        view.setCoverage(nil)
        XCTAssertFalse(view.hasCoverage)
        XCTAssertFalse(view.lastReportedCoverageAvailability)
    }

    /// In a 1,200-point window the graph bar may be too narrow for a Coverage title that counts unknown changes,
    /// depending on the font's metrics. The toggle cuts the title in the middle, should it need to, so both counts
    /// stay in sight, and its tooltip spells the summary out.
    func testTheCoverageToggleKeepsBothCountsInATwelveHundredPointWindow() throws {
        let (window, view) = makeHostedReview(width: 1200)
        let counts = try showPartialCoverage(in: view)
        window.layoutIfNeeded()

        let button = view.coverageButton
        XCTAssertGreaterThan(counts.unknown, 0)
        XCTAssertEqual(button.title, "Coverage (\(counts.untested) untested, \(counts.unknown) unknown)")
        let cell = try XCTUnwrap(button.cell as? NSButtonCell)
        XCTAssertEqual(cell.lineBreakMode, .byTruncatingMiddle, "A cut keeps the title's start and end")
        XCTAssertEqual(button.toolTip, Self.coverageToolTip(counts))

        view.setCoverage(nil)
        XCTAssertEqual(button.toolTip, "Mark changed nodes that no test runs, when the review has coverage")
    }

    /// Held well below its title's width, the toggle cuts the title in the middle, and its tooltip still holds both
    /// counts.
    func testACutCoverageTitleKeepsBothCountsInItsTooltip() throws {
        let (window, view) = makeHostedReview(width: 1200)
        let counts = try showPartialCoverage(in: view)
        let button = view.coverageButton
        let cell = try XCTUnwrap(button.cell as? NSButtonCell)
        let full = cell.cellSize.width
        let narrow = button.widthAnchor.constraint(equalToConstant: (full / 2).rounded())
        narrow.isActive = true
        defer { narrow.isActive = false }
        window.layoutIfNeeded()

        XCTAssertEqual(button.title, "Coverage (\(counts.untested) untested, \(counts.unknown) unknown)")
        XCTAssertEqual(button.frame.width, (full / 2).rounded(), "The constraint holds the toggle narrow")
        XCTAssertLessThan(button.frame.width, cell.cellSize.width, "The title is cut at this width")
        XCTAssertEqual(cell.lineBreakMode, .byTruncatingMiddle, "A cut keeps the title's start and end")
        XCTAssertEqual(button.toolTip, Self.coverageToolTip(counts))
        let summary = try XCTUnwrap(button.toolTip)
        XCTAssertTrue(summary.contains("\(counts.untested) of \(counts.changed)"), summary)
        XCTAssertTrue(summary.contains("\(counts.unknown) have unknown coverage"), summary)
    }

    // MARK: Helpers

    /// Displays the shipping report with coverage of one of its lines, so its changes are untested or unknown, and
    /// returns the toggle's counts.
    private func showPartialCoverage(
        in view: FlowDeltaReviewView
    ) throws -> (untested: Int, unknown: Int, changed: Int) {
        let report = try makeShippingReport()
        view.display(report)
        let lines = [LineCoverage(line: 1, hits: 0)]
        view.setCoverage(FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(path: "Sources/Checkout/Shipping.swift", lines: lines)])
        ))
        let counts = try XCTUnwrap(view.coverageCounts)
        return (counts.untested, counts.unknown, counts.changed)
    }

    /// The Coverage toggle's tooltip with `counts`.
    private static func coverageToolTip(_ counts: (untested: Int, unknown: Int, changed: Int)) -> String {
        "Mark changed nodes that no test runs, when the review has coverage\n"
            + "\(counts.untested) of \(counts.changed) changed nodes are untested or partly tested. "
            + "\(counts.unknown) have unknown coverage."
    }

    /// Hosts the review the way an app does: pinned by constraints inside a window's content view.
    private func makeHostedReview(width: CGFloat) -> (NSWindow, FlowDeltaReviewView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        window.contentView = host
        let view = FlowDeltaReviewView(frame: host.bounds)
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])
        addTeardownBlock { window.close() }
        return (window, view)
    }

    /// Coverage of the shipping report's target in which the added guard (line 2) never ran.
    private func makeCoverage(for report: RevisionFlowDeltaReport) -> FlowCoverageReport {
        let lines = (0 ..< 19).map { LineCoverage(line: $0, hits: $0 == 1 ? 0 : 1) }
        return FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(path: "Sources/Checkout/Shipping.swift", lines: lines)])
        )
    }
}

/// Records state and coverage availability callbacks in the order they arrive, and what the Coverage toggle
/// showed at each availability callback.
@MainActor
private final class AvailabilityRecorder: FlowDeltaReviewViewDelegate {
    enum Event: Equatable {
        case state(FlowReviewChangeCause)
        case availability(Bool)
    }

    var events: [Event] = []
    /// Whether the Coverage toggle was enabled, and its title, at each availability callback.
    var toggles: [(enabled: Bool, title: String)] = []
    var onState: ((FlowDeltaReviewView) -> Void)?

    func flowDeltaReviewView(
        _ view: FlowDeltaReviewView,
        didChange _: FlowReviewState,
        cause: FlowReviewChangeCause
    ) {
        events.append(.state(cause))
        onState?(view)
    }

    func flowDeltaReviewView(_ view: FlowDeltaReviewView, didChangeCoverageAvailability hasCoverage: Bool) {
        events.append(.availability(hasCoverage))
        XCTAssertEqual(view.hasCoverage, hasCoverage)
        toggles.append((view.coverageButton.isEnabled, view.coverageButton.title))
    }
}

/// A delegate that leaves the availability callback to the protocol's default.
@MainActor
private final class StateOnlyDelegate: FlowDeltaReviewViewDelegate {
    var states = 0

    func flowDeltaReviewView(_: FlowDeltaReviewView, didChange _: FlowReviewState, cause _: FlowReviewChangeCause) {
        states += 1
    }
}
