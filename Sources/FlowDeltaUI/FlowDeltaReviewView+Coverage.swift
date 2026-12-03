import AppKit
import FlowDeltaCore

/// The coverage overlay. Coverage from the host enables the Coverage toggle and the toggle counts the report's
/// untested changes; while it is on, Delta badges each untested changed node and the source gutter marks its lines.
public extension FlowDeltaReviewView {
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

    /// The Coverage toggle's title: "Coverage", with the report's count of untested changes when it has coverage.
    var coverageButtonTitle: String {
        displayedCoverage.map { "Coverage (\($0.untestedChanges.count) untested)" } ?? "Coverage"
    }

    /// How much of the report's changed code is untested, for the Coverage toggle's help.
    var coverageSummary: String? {
        displayedCoverage.map { coverage in
            let changed = coverage.changedNodeCount
            return "\(coverage.untestedChanges.count) of \(changed) changed \(changed == 1 ? "node is" : "nodes are") "
                + "untested or partly tested."
        }
    }

    func applyCoverageReport(_ report: FlowCoverageReport?) {
        overlays.coverage = report
        updateOverlayControls()
        redrawDeltaOverlays()
        sourceView.reloadMarks()
    }

    /// Adds each node's coverage to its decoration while the coverage overlay is on.
    func applyCoverage(to decorations: inout [StableID: FlowNodeDecoration], projection _: FunctionDeltaProjection) {
        guard let coverage = shownCoverage, let currentFunction,
              let function = coverage.functions.first(where: { $0.id == currentFunction.id })
        else { return }
        for node in function.nodes where decorations[node.id] != nil {
            decorations[node.id]?.coverage = node.status
        }
    }
}
