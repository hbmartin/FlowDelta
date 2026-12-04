import FlowDeltaCore
import FlowDeltaMatch
import Foundation

/// Compares two iterations of a branch, such as before and after a force-push: how each function's flow change in
/// the previous iteration (base1..head1) compares with its change in the new one (base2..head2).
///
/// 1. **Pairing.** Every changed callable of each report is a candidate, with its function delta when the report
///    has one. Candidates pair only when their identity says they are one function: the same base entity (by ID,
///    then by kind, path and qualified name); after a rebase, bases that `EntityMatcher` matches across the upstream
///    change, such as a function in a file renamed upstream; then the same target declaration (kind, path and
///    qualified name). Functions both iterations add, without a base, also pair when `EntityMatcher` over every
///    callable of both iterations' changed files matches them by exact name or by signature. A previous candidate
///    left over is `<` (dropped); a new one is `>` (introduced). In a file whose analysis failed in either
///    iteration, what the other iteration changes is unknown, so a candidate left over there gets no row; a warning
///    names the file instead.
/// 2. **Targets.** A pair's targets are compared node by node: GumTree maps head1's body to head2's, and
///    `MatchedFlowDeltaBuilder` builds the iteration delta from the flow graphs the reports embed. Targets with the
///    same body need no comparison. When a body has more syntax nodes than the whole-body limit, or a report has no
///    flow graph for a target, the bodies are compared by structural hash instead, with a diagnostic.
/// 3. **Bases.** When a pair's bases differ, as after a rebase, and some differing statement was left alone by both
///    authors, the two bases are compared the same way, so a statement only the base changed is marked `rebased`
///    rather than attributed to the author.
///
/// The result depends only on the reports' contents, not on the order of their changes or deltas or on how many
/// pairs are compared at once.
public struct FlowInterdiffAnalyzer: Sendable {
    let entityMatcher = EntityMatcher()
    let syntaxMatcher = GumTreeMatcher()
    let deltaBuilder = MatchedFlowDeltaBuilder()

    public init() {}

    /// Compares two saved or analyzed reports without running Git, up to `maximumConcurrency` pairs at once.
    ///
    /// `upstream` is the comparison from the previous report's base to the new one's, the change a rebase brought in.
    /// It pairs a function whose base it renamed, moved to another file or gave another signature. Without it, only
    /// such changes inside files whose base both reports have are followed.
    ///
    /// The whole-body limit is `options.maximumSyntaxNodesPerEntity`, or `limits.maximumSyntaxNodesPerEntity` when
    /// the options leave it nil. Throws only `CancellationError`, when the calling task is cancelled.
    public func interdiff(
        previous: RevisionFlowDeltaReport,
        current: RevisionFlowDeltaReport,
        upstream: RevisionComparison? = nil,
        limits: AnalysisLimits = .default,
        options: FlowInterdiffOptions = .init(),
        maximumConcurrency: Int = ProcessInfo.processInfo.activeProcessorCount
    ) async throws -> FlowInterdiff {
        try await interdiff(
            previous: previous,
            current: current,
            limits: limits,
            options: options,
            maximumConcurrency: maximumConcurrency
        ) { upstream }
    }

    /// Compares two reports, calling `loadUpstream` for the upstream change at most once, and only when the bases
    /// differ and both sides have a function with a base left unpaired.
    ///
    /// The comparison prefers `DeepStackExecutor`: comparing two bodies nested as deep as
    /// `AnalysisLimits.maximumSyntaxDepth` overflows the 512 KB stack of a Swift concurrency thread.
    private func interdiff(
        previous: RevisionFlowDeltaReport,
        current: RevisionFlowDeltaReport,
        limits: AnalysisLimits,
        options: FlowInterdiffOptions,
        maximumConcurrency: Int,
        loadUpstream: () async throws -> RevisionComparison?
    ) async throws -> FlowInterdiff {
        try await withTaskExecutorPreference(DeepStackExecutor.shared) {
            try await interdiffOnPreferredExecutor(
                previous: previous,
                current: current,
                limits: limits,
                options: options,
                maximumConcurrency: maximumConcurrency,
                loadUpstream: loadUpstream
            )
        }
    }

    /// `interdiff`, on whichever executor the task prefers.
    private func interdiffOnPreferredExecutor(
        previous: RevisionFlowDeltaReport,
        current: RevisionFlowDeltaReport,
        limits: AnalysisLimits,
        options: FlowInterdiffOptions,
        maximumConcurrency: Int,
        loadUpstream: () async throws -> RevisionComparison?
    ) async throws -> FlowInterdiff {
        try Task.checkCancellation()
        let previousSources = Self.sources(of: previous)
        let currentSources = Self.sources(of: current)
        let pairing = try await pair(
            previousSources,
            currentSources,
            callables: (
                Self.callables(of: previous, sources: previousSources),
                Self.callables(of: current, sources: currentSources)
            )
        ) {
            guard previous.base != current.base else { return nil }
            return try await Self.baseCallables(
                previous: (previous, previousSources),
                current: (current, currentSources),
                upstream: loadUpstream(),
                limits: limits
            )
        }
        let unanalyzed = UnanalyzedFiles(previous, current)
        var rows = pairing.dropped.filter { !unanalyzed.contains(previousSources[$0].change) }
            .map { FlowInterdiffRow.unpaired(previousSources[$0], from: .previous) }
        rows += pairing.introduced.filter { !unanalyzed.contains(currentSources[$0].change) }
            .map { FlowInterdiffRow.unpaired(currentSources[$0], from: .current) }
        let compared = try await compareConcurrently(
            pairing.pairs.map { (previousSources[$0.previous], currentSources[$0.current]) },
            limits: ComparisonLimits(
                syntaxNodes: options.maximumSyntaxNodesPerEntity ?? limits.maximumSyntaxNodesPerEntity,
                nodesPerRow: options.maximumNodesPerRow
            ),
            maximumConcurrency: maximumConcurrency
        )
        rows += compared.map(\.row)
        let unchangedCount = rows.count { $0.marker == .same }
        return FlowInterdiff(
            previous: FlowInterdiffRange(base: previous.base, target: previous.target),
            current: FlowInterdiffRange(base: current.base, target: current.target),
            rows: options.includeUnchanged ? rows : rows.filter { $0.marker != .same },
            unchangedCount: unchangedCount,
            diagnostics: compared.flatMap(\.diagnostics)
                + previous.analysisErrors(labeled: "Previous iteration")
                + current.analysisErrors(labeled: "New iteration")
                + unanalyzed.notes(reports: ("the previous iteration", "the new iteration", "both iterations")) {
                    "Not compared: \($0) could not be analyzed in \($1), so its functions that only one iteration "
                        + "changes are left out."
                }
        )
    }

    /// Loads and analyzes both iterations' comparisons, previous first, then compares their reports. When their
    /// bases are two different commits and a function with a base is left unpaired on both sides, it also loads the
    /// comparison of the two bases, the upstream change, to pair functions whose base it renamed or moved.
    ///
    /// `loadComparison` loads the comparison a spec names, so any revision source works. With FlowDeltaGit:
    ///
    /// ```swift
    /// let provider = GitCLIRevisionProvider()
    /// let interdiff = try await FlowInterdiffAnalyzer().interdiff(previous: first, current: second) { spec in
    ///     try await provider.comparison(repositoryURL: repository, spec: spec, limits: limits)
    /// }
    /// ```
    ///
    /// Each analysis runs up to `maximumConcurrency` file parses or function deltas at once and groups no concerns;
    /// the comparison of the reports runs up to `maximumConcurrency` pairs at once.
    public func interdiff(
        previous: RevisionSpec,
        current: RevisionSpec,
        limits: AnalysisLimits = .default,
        options: FlowInterdiffOptions = .init(),
        maximumConcurrency: Int = ProcessInfo.processInfo.activeProcessorCount,
        loadComparison: (RevisionSpec) async throws -> RevisionComparison
    ) async throws -> FlowInterdiff {
        let analyzer = FlowDeltaAnalyzer(groupConcerns: { _ in [] })
        var reports: [RevisionFlowDeltaReport] = []
        for spec in [previous, current] {
            let comparison = try await loadComparison(spec)
            try Task.checkCancellation()
            try await reports.append(analyzer.analyzeConcurrently(
                comparison,
                limits: limits,
                maximumConcurrency: maximumConcurrency
            ))
        }
        let bases = (previous: reports[0].base, current: reports[1].base)
        return try await interdiff(
            previous: reports[0],
            current: reports[1],
            limits: limits,
            options: options,
            maximumConcurrency: maximumConcurrency
        ) {
            let commits = [bases.previous, bases.current].allSatisfy { ![.index, .workingTree].contains($0) }
            guard commits, bases.previous != bases.current else { return nil }
            return try await loadComparison(.commits(bases.previous.value, bases.current.value))
        }
    }

    /// Every changed callable of `report` with its function delta, in file order, then any function delta whose
    /// change the file does not list.
    static func sources(of report: RevisionFlowDeltaReport) -> [FlowInterdiffSource] {
        var sources: [FlowInterdiffSource] = []
        for file in report.files {
            let functions = FunctionDeltaLookup(file.functionDeltas)
            var listed: Set<StableID> = []
            for change in file.entityChanges
                where change.kind != .unchanged && SourceAnalyzer.supportsFlow(change.new?.kind ?? change.old?.kind)
            {
                let function = functions.function(for: change)
                if let function {
                    listed.insert(function.id)
                }
                sources.append(FlowInterdiffSource(change: change, function: function))
            }
            for function in file.functionDeltas where !listed.contains(function.id) {
                sources.append(FlowInterdiffSource(change: function.entityChange, function: function))
            }
        }
        return sources
    }

    /// Every callable on the target side of `report`'s files, changed or not, and the targets of `sources`.
    static func callables(of report: RevisionFlowDeltaReport, sources: [FlowInterdiffSource]) -> [SourceEntity] {
        var seen: Set<StableID> = []
        let targets = report.entityChanges.compactMap(\.new) + sources.compactMap(\.change.new)
        return targets.filter { SourceAnalyzer.supportsFlow($0.kind) && seen.insert($0.id).inserted }
    }

    /// The limits one pair's comparison keeps to.
    struct ComparisonLimits: Sendable {
        /// The most syntax nodes a body may have to be compared node by node.
        let syntaxNodes: Int
        /// The most differing statements a row lists.
        let nodesPerRow: Int
    }

    /// Compares each pair, up to `maximumConcurrency` at once, and returns the results in pair order.
    private func compareConcurrently(
        _ pairs: [(previous: FlowInterdiffSource, current: FlowInterdiffSource)],
        limits: ComparisonLimits,
        maximumConcurrency: Int
    ) async throws -> [PairComparison] {
        let width = max(1, maximumConcurrency)
        return try await withThrowingTaskGroup(of: (Int, PairComparison).self) { group in
            var results = [PairComparison?](repeating: nil, count: pairs.count)
            for (index, pair) in pairs.enumerated() {
                if index >= width, let (finished, result) = try await group.next() {
                    results[finished] = result
                }
                group.addTask {
                    try Task.checkCancellation()
                    return (index, compare(pair.previous, pair.current, limits: limits))
                }
            }
            while let (finished, result) = try await group.next() {
                results[finished] = result
            }
            return results.compactMap(\.self)
        }
    }
}
