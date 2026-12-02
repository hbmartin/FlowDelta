@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// Options of `analyze` that append feature documents, such as paths or coverage, to its output. None exist yet.
struct AnalyzeFeatureOptions: ParsableArguments {
    /// The appendices the options ask for, computed from the analyzed report, in the order outputs list them.
    func appendices(for _: RevisionFlowDeltaReport) throws -> [any FlowDeltaExportAppendix] {
        []
    }
}
