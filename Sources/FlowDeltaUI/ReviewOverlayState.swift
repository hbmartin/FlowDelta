import FlowDeltaCore

/// The overlays drawn on top of the Delta presentation. Each is off until a control or the host turns it on.
struct ReviewOverlayState: Hashable {
    /// Whether fully retained regions are collapsed into summary nodes.
    var collapsesUnchanged = false
    /// Whether untested changes are marked, when `coverage` is set.
    var showsCoverage = false
    /// The ID of the highlighted execution path, if any.
    var highlightedPathID: String?
    /// The coverage the host supplied for the displayed report.
    var coverage: FlowCoverageReport?
    /// The changed paths the host supplied for the displayed report.
    var paths: FlowPathDeltaReport?
    /// The highlighted path's nodes Collapse Unchanged kept unfolded when the graph was last drawn.
    var drawnPath = ReviewDrawnPath()
    /// The regions the reviewer expanded and the summaries on screen while Collapse Unchanged is on.
    var regionCollapse = ReviewRegionCollapseState()
}
