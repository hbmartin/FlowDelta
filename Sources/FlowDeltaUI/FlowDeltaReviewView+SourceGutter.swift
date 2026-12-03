import FlowDeltaCore

/// The source pane's change gutter: the marks of whichever side of a changed file the pane shows.
extension FlowDeltaReviewView {
    /// The marks of `snapshot` when it is a side of a file in the displayed report: its hunks, its functions' node
    /// states as the noise policy shows them and, while the coverage overlay is on, untested lines.
    func sourceMarks(for snapshot: SourceSnapshot) -> FlowSourceMarks? {
        let files = [currentFile].compactMap(\.self) + (currentReport?.files ?? [])
        for file in files {
            if file.comparison.new == snapshot {
                return FlowSourceMarks(file: file, side: .target, coverage: shownCoverage, noise: noisePolicy)
            }
            if file.comparison.old == snapshot {
                return FlowSourceMarks(file: file, side: .base, noise: noisePolicy)
            }
        }
        return nil
    }
}
