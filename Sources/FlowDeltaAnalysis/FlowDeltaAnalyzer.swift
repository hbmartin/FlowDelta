import FlowDeltaCore
import FlowDeltaParse
import Foundation

public struct FlowDeltaAnalyzer: Sendable {
    private let groupConcerns: @Sendable (RevisionFlowDeltaReport) throws -> [FlowConcern]

    public init() {
        self.init(groupConcerns: { try HeuristicConcernGrouper().regroupedConcerns(for: $0) })
    }

    init(groupConcerns: @escaping @Sendable (RevisionFlowDeltaReport) throws -> [FlowConcern]) {
        self.groupConcerns = groupConcerns
    }

    /// Analyzes every file in `comparison`. When the calling task is cancelled, analysis stops at the next file,
    /// entity or function and throws `CancellationError`.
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

    /// Analyzes a comparison with optional compiler-resolved Swift extension bindings for its target revision.
    public func analyze(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits = .default,
        swiftExtensionScopes: SwiftExtensionScopeContext
    ) throws -> RevisionFlowDeltaReport {
        let pipeline = pipeline(for: comparison, limits: limits, swiftExtensionScopes: swiftExtensionScopes)
        var files: [ParsedFile] = []
        for file in comparison.files {
            try Task.checkCancellation()
            try files.append(ParsedFile(
                comparison: file,
                old: pipeline.parse(file.old),
                new: pipeline.parse(file.new)
            ))
        }
        let revision = pipeline.triage(comparison, files: files)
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
            groupConcerns: groupConcerns
        )
    }

    /// Only exceeding an analysis limit is a resource limit; any other failure to analyze a file is a FlowDelta
    /// invariant violation, so hosts don't suggest raising a limit that would not help.
    static func diagnosticCode(for error: any Error) -> DiagnosticCode {
        if case SourceSyntaxParserError.nodeLimitExceeded = error {
            return .resourceLimit
        }
        return .internalInvariant
    }
}
