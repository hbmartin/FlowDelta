import FlowDeltaCore

/// Previews where two branches' changes may interact, by analyzing each branch against a shared base.
///
/// The analyzer loads its comparisons through a closure, so any revision source works. With FlowDeltaGit:
///
/// ```swift
/// let provider = GitCLIRevisionProvider()
/// let preview = try await FlowConflictAnalyzer().preview(left: "feature-a", right: "feature-b") { spec in
///     try await provider.comparison(repositoryURL: repository, spec: spec, limits: limits)
/// }
/// ```
public struct FlowConflictAnalyzer: Sendable {
    /// Loads the comparison a revision spec names, such as `GitCLIRevisionProvider.comparison(repositoryURL:spec:)`.
    public typealias LoadComparison = @Sendable (RevisionSpec) async throws -> RevisionComparison

    private let analyzer: FlowDeltaAnalyzer
    private let limits: AnalysisLimits

    public init(limits: AnalysisLimits = .default) {
        analyzer = FlowDeltaAnalyzer()
        self.limits = limits
    }

    /// The comparisons a preview analyzes: `base`, or else the merge base of `left` and `right`, with each branch.
    ///
    /// A merge base resolves when each comparison loads, so both comparisons report the same base commit.
    public static func specs(
        left: String,
        right: String,
        base: String? = nil
    ) throws -> (left: RevisionSpec, right: RevisionSpec) {
        let endpoint: RevisionEndpoint = base.map { .commit($0) } ?? .mergeBase(left, right)
        return try (
            RevisionSpec(base: endpoint, target: .commit(left)),
            RevisionSpec(base: endpoint, target: .commit(right))
        )
    }

    /// Loads and analyzes both branches against their base, at the same time, and previews where their changes
    /// may interact. Throws what loading or analysis throws, and `FlowConflictPreviewError.baseMismatch` when the
    /// loaded comparisons have different bases.
    public func preview(
        left: String,
        right: String,
        base: String? = nil,
        options: FlowConflictOptions = .init(),
        loadComparison: LoadComparison
    ) async throws -> FlowConflictPreview {
        let specs = try Self.specs(left: left, right: right, base: base)
        return try await withTaskExecutorPreference(DeepStackExecutor.readyShared()) {
            async let leftReport = report(specs.left, loadComparison: loadComparison)
            async let rightReport = report(specs.right, loadComparison: loadComparison)
            let reports = try await (left: leftReport, right: rightReport)
            return try FlowConflictPreview.make(left: reports.left, right: reports.right, options: options)
        }
    }

    /// Analyzes two comparisons that share a base and previews where their changes may interact. It runs on a
    /// thread with a deep stack, `DeepStack.run`, and blocks the calling thread until it ends.
    public func preview(
        left: RevisionComparison,
        right: RevisionComparison,
        options: FlowConflictOptions = .init()
    ) throws -> FlowConflictPreview {
        guard left.base == right.base else {
            throw FlowConflictPreviewError.baseMismatch(left: left.base, right: right.base)
        }
        return try DeepStack.run {
            try FlowConflictPreview.make(
                left: analyzer.analyze(left, limits: limits),
                right: analyzer.analyze(right, limits: limits),
                options: options
            )
        }
    }

    private func report(
        _ spec: RevisionSpec,
        loadComparison: LoadComparison
    ) async throws -> RevisionFlowDeltaReport {
        let comparison = try await loadComparison(spec)
        try Task.checkCancellation()
        return try await analyzer.analyzeConcurrently(comparison, limits: limits)
    }
}
