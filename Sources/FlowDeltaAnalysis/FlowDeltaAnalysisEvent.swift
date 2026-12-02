import FlowDeltaCore

/// A step of a streamed revision analysis.
///
/// Events arrive in stage order: `started`, one `fileTriaged` per file, one `functionDelta` per function delta,
/// `callGraph`, `concerns` and finally `finished`. Within a stage, events follow the report's file order and each
/// file's triage order.
public enum FlowDeltaAnalysisEvent: Hashable, Sendable {
    /// Analysis started on this many files: each pair of old and new paths in the comparison once.
    case started(fileCount: Int)
    /// Triage assigned these entity changes to the file at `path`.
    case fileTriaged(path: String, changes: [EntityChange])
    /// A changed callable's function delta.
    case functionDelta(FunctionFlowDelta)
    /// The call graph of every entity change.
    case callGraph(CallGraph)
    /// The report's concern groups, empty when the revision has none.
    case concerns([FlowConcern])
    /// The finished report, equal to the one `FlowDeltaAnalyzer.analyze` returns.
    case finished(RevisionFlowDeltaReport)
}
