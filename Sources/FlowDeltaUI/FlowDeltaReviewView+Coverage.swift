import AppKit
import FlowDeltaCore

/// The coverage overlay. Coverage from the host enables the Coverage toggle and the toggle counts the report's
/// untested changes; while it is on, Delta badges each untested changed node and the source gutter marks its lines.
public extension FlowDeltaReviewView {
    /// Whether the host's coverage covers the displayed report, which enables the Coverage toggle. The delegate
    /// hears of each change, so a host command that shows coverage can be enabled with the toggle.
    var hasCoverage: Bool {
        displayedCoverage != nil
    }

    /// The coverage of the displayed report, from `FlowCoverageReport(report:provider:options:)`, or nil to drop it.
    /// It enables the Coverage toggle without turning it on. Coverage of another revision range is ignored.
    func setCoverage(_ report: FlowCoverageReport?) {
        performHostChange { applyCoverageReport(report) }
    }
}

extension FlowDeltaReviewView {
    /// The host's coverage, when it covers the displayed report.
    var displayedCoverage: FlowCoverageReport? {
        guard let coverage = overlays.coverage, let currentReport,
              coverage.base == currentReport.base, coverage.target == currentReport.target
        else { return nil }
        return coverage
    }

    /// The coverage the overlays draw: the displayed coverage while the Coverage toggle is on.
    var shownCoverage: FlowCoverageReport? {
        overlays.showsCoverage ? displayedCoverage : nil
    }

    /// The Coverage toggle's title: "Coverage", with the report's count of untested changes when it has coverage,
    /// and of changes whose coverage is unknown when there are any, so none untested never reads as all tested.
    var coverageButtonTitle: String {
        coverageCounts.map { counts in
            counts.unknown > 0
                ? "Coverage (\(counts.untested) untested, \(counts.unknown) unknown)"
                : "Coverage (\(counts.untested) untested)"
        } ?? "Coverage"
    }

    /// How much of the report's changed code is untested, and how much has no coverage to tell, for the Coverage
    /// toggle's help.
    var coverageSummary: String? {
        coverageCounts.map { counts in
            let untested = "\(counts.untested) of \(counts.changed) changed \(counts.changed == 1 ? "node is" : "nodes are") "
                + "untested or partly tested."
            guard counts.unknown > 0 else { return untested }
            return untested + " \(counts.unknown) \(counts.unknown == 1 ? "has" : "have") unknown coverage."
        }
    }

    /// The displayed coverage's changed nodes that could hold tested code, those of them that are untested or
    /// partly tested, and those whose coverage is unknown, counting only the changes the noise policy shows, as
    /// Delta badges them.
    var coverageCounts: (untested: Int, unknown: Int, changed: Int)? {
        guard let coverage = displayedCoverage, let currentReport else { return nil }
        let states = shownNodeStates(of: currentReport)
        var counts = (untested: 0, unknown: 0, changed: 0)
        for node in coverage.functions.lazy.flatMap(\.nodes) where node.status != .notApplicable {
            guard Self.countsCoverage(of: states[node.id] ?? node.state) else { continue }
            counts.changed += 1
            if node.status.isUntested {
                counts.untested += 1
            } else if node.status == .unknown {
                counts.unknown += 1
            }
        }
        return counts
    }

    /// The state of each node of `report`'s function deltas as the noise policy shows it.
    private func shownNodeStates(of report: RevisionFlowDeltaReport) -> [StableID: DeltaState] {
        var states: [StableID: DeltaState] = [:]
        for function in report.files.lazy.flatMap(\.functionDeltas) {
            let shown = noisePolicy == .showAll ? function : FlowNoiseFilter.apply(noisePolicy, to: function).function
            for node in shown.nodes {
                states[node.id] = node.state
            }
        }
        return states
    }

    /// Whether coverage counts for a node in `state`: an added, modified or affected one.
    private static func countsCoverage(of state: DeltaState) -> Bool {
        state == .added || state == .modified || state == .affected
    }

    func applyCoverageReport(_ report: FlowCoverageReport?) {
        overlays.coverage = report
        updateOverlayControls()
        redrawDeltaOverlays()
        sourceView.reloadMarks()
    }

    /// Adds each node's coverage to its decoration while the coverage overlay is on. Functions that share the
    /// displayed function's ID, such as overloads that differ only in their return type, are told apart by their
    /// nodes' IDs.
    func applyCoverage(to decorations: inout [StableID: FlowNodeDecoration], projection _: FunctionDeltaProjection) {
        guard let coverage = shownCoverage, let currentFunction else { return }
        for function in coverage.functions where function.id == currentFunction.id {
            for node in function.nodes where decorations[node.id] != nil {
                decorations[node.id]?.coverage = node.status
            }
        }
    }
}
