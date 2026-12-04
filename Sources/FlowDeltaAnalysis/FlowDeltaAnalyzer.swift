import FlowDeltaCore
import FlowDeltaParse
import Foundation

public struct FlowDeltaAnalyzer: Sendable {
    private let stages: AnalysisStages

    public init() {
        self.init(stages: AnalysisStages())
    }

    init(groupConcerns: @escaping @Sendable (RevisionFlowDeltaReport) throws -> [FlowConcern]) {
        self.init(stages: AnalysisStages(groupConcerns: groupConcerns))
    }

    init(stages: AnalysisStages) {
        self.stages = stages
    }

    /// Analyzes every file in `comparison`. When the calling task is cancelled, analysis stops at the next file,
    /// entity or function and throws `CancellationError`.
    ///
    /// A pair of old and new paths that the comparison lists more than once is analyzed once, and its file delta
    /// warns about the repeats.
    ///
    /// The analysis runs on a thread with a deep stack, `DeepStack.run`, and blocks the calling thread until it
    /// ends, so a file nested as deep as `AnalysisLimits.maximumSyntaxDepth` analyzes on any calling thread.
    public func analyze(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits = .default
    ) throws -> RevisionFlowDeltaReport {
        try analyze(
            comparison,
            limits: limits,
            swiftExtensionScopes: SwiftExtensionScopeContext(targetRevision: comparison.target, bindings: [])
        )
    }

    /// Analyzes a comparison with optional compiler-resolved Swift extension bindings for its target revision. Like
    /// `analyze(_:limits:)`, it runs on a thread with a deep stack and blocks the calling thread until it ends.
    public func analyze(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits = .default,
        swiftExtensionScopes: SwiftExtensionScopeContext
    ) throws -> RevisionFlowDeltaReport {
        try DeepStack.run {
            try analyzeOnThisThread(comparison, limits: limits, swiftExtensionScopes: swiftExtensionScopes)
        }
    }

    /// The serial analysis, on the calling thread.
    private func analyzeOnThisThread(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits,
        swiftExtensionScopes: SwiftExtensionScopeContext
    ) throws -> RevisionFlowDeltaReport {
        let pipeline = pipeline(for: comparison, limits: limits, swiftExtensionScopes: swiftExtensionScopes)
        var files: [ParsedFile] = []
        for file in pipeline.distinctFiles(of: comparison) {
            try Task.checkCancellation()
            try files.append(ParsedFile(
                comparison: file.comparison,
                old: pipeline.parse(file.comparison.old),
                new: pipeline.parse(file.comparison.new),
                ignoredRepeats: file.ignoredRepeats
            ))
        }
        let revision = try pipeline.triage(comparison, files: files)
        var flows: [ChangeFlow] = []
        for request in revision.flowRequests {
            try flows.append(pipeline.flow(for: request, in: revision))
        }
        return try pipeline.report(
            revision,
            assembled: pipeline.assemble(revision, flows: flows),
            callGraph: pipeline.callGraph(for: revision)
        )
    }

    /// The stages of analyzing `comparison`. Without a scope context, the analysis has no Swift extension bindings.
    func pipeline(
        for comparison: RevisionComparison,
        limits: AnalysisLimits,
        swiftExtensionScopes: SwiftExtensionScopeContext?
    ) -> AnalysisPipeline {
        AnalysisPipeline(
            limits: limits,
            swiftExtensionScopes: swiftExtensionScopes
                ?? SwiftExtensionScopeContext(targetRevision: comparison.target, bindings: []),
            stages: stages
        )
    }

    /// Only exceeding an analysis limit is a resource limit; any other failure to analyze a file is a FlowDelta
    /// invariant violation, so hosts don't suggest raising a limit that would not help.
    static func diagnosticCode(for error: any Error) -> DiagnosticCode {
        switch error {
        case SourceSyntaxParserError.nodeLimitExceeded, SourceSyntaxParserError.nestingLimitExceeded:
            .resourceLimit
        default:
            .internalInvariant
        }
    }
}

/// The work behind the stages that tests replace: grouping concerns, building one callable's flow graphs, and
/// building the call graph.
struct AnalysisStages: Sendable {
    var groupConcerns: @Sendable (RevisionFlowDeltaReport) throws -> [FlowConcern] = {
        try HeuristicConcernGrouper().regroupedConcerns(for: $0)
    }

    var buildFlow: @Sendable (SourceEntity, SourceLanguage, AnalysisLimits) throws -> EntityFlow = {
        try SourceAnalyzer().flow(for: $0, language: $1, limits: $2)
    }

    var buildCallGraph: @Sendable ([FileFlowDelta], RevisionPythonImports) -> CallGraph = {
        CallGraphBuilder().build(files: $0, pythonImports: $1)
    }
}
