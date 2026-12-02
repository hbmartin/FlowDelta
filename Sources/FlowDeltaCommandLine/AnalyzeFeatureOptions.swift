@preconcurrency import ArgumentParser
import FlowDeltaCore

/// Options of `analyze` that append feature documents, such as paths or coverage, to its output. None exist yet.
struct AnalyzeFeatureOptions: ParsableArguments {
    /// The appendices the options ask for, computed from the analyzed report, in the order outputs list them.
    ///
    /// The element type stands in for the export appendix protocol until it is available here.
    func appendices(for _: RevisionFlowDeltaReport) throws -> [any Sendable] {
        []
    }
}
