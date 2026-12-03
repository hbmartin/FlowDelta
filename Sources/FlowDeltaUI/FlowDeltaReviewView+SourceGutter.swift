import FlowDeltaCore

/// The source pane's change gutter: the marks of whichever side of a changed file the pane shows.
extension FlowDeltaReviewView {
    /// The marks of `snapshot` when it is a side of a file in the displayed report: its hunks, its functions' node
    /// states as the noise policy shows them and, while the coverage overlay is on, untested lines. Marks made from
    /// the same inputs as the last are reused.
    func sourceMarks(for snapshot: SourceSnapshot) -> FlowSourceMarks? {
        let files = [currentFile].compactMap(\.self) + (currentReport?.files ?? [])
        for file in files {
            let side: FlowExplainSide
            if file.comparison.new == snapshot {
                side = .target
            } else if file.comparison.old == snapshot {
                side = .base
            } else {
                continue
            }
            let inputs = ReviewSourceMarksInputs(
                file: file,
                side: side,
                noise: noisePolicy,
                coverage: side == .target ? shownCoverage : nil
            )
            return sourceView.marks(for: inputs) {
                FlowSourceMarks(file: file, side: side, coverage: inputs.coverage, noise: inputs.noise)
            }
        }
        return nil
    }
}

/// What a side's gutter marks are made from. Equal inputs make equal marks.
struct ReviewSourceMarksInputs: Hashable {
    let file: FileFlowDelta
    let side: FlowExplainSide
    let noise: FlowNoisePolicy
    let coverage: FlowCoverageReport?
}
