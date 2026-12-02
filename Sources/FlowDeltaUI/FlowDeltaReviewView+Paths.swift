import FlowDeltaCore

/// Paths overlay hooks. The paths overlay fills these in.
extension FlowDeltaReviewView {
    /// The nodes the highlighted path runs through, or nil when no path is highlighted.
    func highlightedPathNodeIDs() -> Set<StableID>? {
        nil
    }
}
