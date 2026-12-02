import FlowDeltaCore
import FlowDeltaMatch
import Foundation

/// Compares two iterations of a branch, such as before and after a force-push: how each function's flow change in
/// the previous iteration (base1..head1) compares with its change in the new one (base2..head2).
///
/// 1. **Pairing.** Every changed callable of each report is a candidate, with its function delta when the report
///    has one. `EntityMatcher` pairs the candidates' targets (head1 against head2) with the tiers of triage, then
///    pairs the rest by their bases, which pairs functions both iterations remove. A previous candidate left over
///    is `<` (dropped); a new one is `>` (introduced).
/// 2. **Targets.** A pair's targets are compared node by node: GumTree maps head1's body to head2's, and
///    `MatchedFlowDeltaBuilder` builds the iteration delta from the flow graphs the reports embed. Targets with the
///    same body need no comparison. When a body has more syntax nodes than `maximumSyntaxNodesPerEntity`, or a
///    report has no flow graph for a target, the bodies are compared by structural hash instead, with a diagnostic.
/// 3. **Bases.** When a pair's bases differ, as after a rebase, the two bases are compared the same way, so a
///    statement the author left alone in both iterations and the base changed is marked `rebased` rather than
///    attributed to the author.
///
/// The result depends only on the reports' contents, not on the order of their changes or deltas.
public struct FlowInterdiffAnalyzer: Sendable {
    let entityMatcher = EntityMatcher()
    let syntaxMatcher = GumTreeMatcher()
    let deltaBuilder = MatchedFlowDeltaBuilder()

    public init() {}

    /// Compares two saved or analyzed reports without running Git. Throws only `CancellationError`, when the
    /// calling task is cancelled.
    public func interdiff(
        previous: RevisionFlowDeltaReport,
        current: RevisionFlowDeltaReport,
        options: FlowInterdiffOptions = .init()
    ) throws -> FlowInterdiff {
        let previousSources = Self.sources(of: previous)
        let currentSources = Self.sources(of: current)
        let pairing = pair(previousSources, currentSources)
        var rows = pairing.dropped.map { FlowInterdiffRow.unpaired(previousSources[$0], from: .previous) }
        rows += pairing.introduced.map { FlowInterdiffRow.unpaired(currentSources[$0], from: .current) }
        var diagnostics: [AnalysisDiagnostic] = []
        for (previousIndex, currentIndex) in pairing.pairs {
            try Task.checkCancellation()
            let compared = compare(previousSources[previousIndex], currentSources[currentIndex], options: options)
            rows.append(compared.row)
            diagnostics += compared.diagnostics
        }
        let unchangedCount = rows.count { $0.marker == .same }
        return FlowInterdiff(
            previous: FlowInterdiffRange(base: previous.base, target: previous.target),
            current: FlowInterdiffRange(base: current.base, target: current.target),
            rows: options.includeUnchanged ? rows : rows.filter { $0.marker != .same },
            unchangedCount: unchangedCount,
            diagnostics: diagnostics
        )
    }

    /// Loads and analyzes both iterations' comparisons, previous first, then compares their reports.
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
    /// Each analysis runs up to `maximumConcurrency` file parses or function deltas at once and groups no concerns.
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
        return try interdiff(previous: reports[0], current: reports[1], options: options)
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

    /// Candidates paired by index, and the indices left unpaired on each side, in index order.
    struct Pairing {
        var pairs: [(previous: Int, current: Int)] = []
        var dropped: [Int]
        var introduced: [Int]
    }

    /// Pairs the candidates by their targets, then the rest by their bases.
    func pair(_ previous: [FlowInterdiffSource], _ current: [FlowInterdiffSource]) -> Pairing {
        var pairing = Pairing(dropped: Array(previous.indices), introduced: Array(current.indices))
        for side in [\EntityChange.new, \EntityChange.old] {
            let matched = match(
                pairing.dropped.compactMap { index in previous[index].change[keyPath: side].map { (index, $0) } },
                pairing.introduced.compactMap { index in current[index].change[keyPath: side].map { (index, $0) } }
            )
            pairing.pairs += matched
            let pairedPrevious = Set(matched.map(\.previous))
            let pairedCurrent = Set(matched.map(\.current))
            pairing.dropped.removeAll(where: pairedPrevious.contains)
            pairing.introduced.removeAll(where: pairedCurrent.contains)
        }
        pairing.pairs.sort { ($0.previous, $0.current) < ($1.previous, $1.current) }
        return pairing
    }

    /// The candidate pairs whose entities `EntityMatcher` matches.
    private func match(
        _ previous: [(index: Int, entity: SourceEntity)],
        _ current: [(index: Int, entity: SourceEntity)]
    ) -> [(previous: Int, current: Int)] {
        guard !previous.isEmpty, !current.isEmpty else { return [] }
        let previousIndex = Dictionary(
            previous.map { ($0.entity.id, $0.index) },
            uniquingKeysWith: { first, _ in first }
        )
        let currentIndex = Dictionary(current.map { ($0.entity.id, $0.index) }, uniquingKeysWith: { first, _ in first })
        let triage = entityMatcher.triage(old: previous.map(\.entity), new: current.map(\.entity))
        return triage.matches.compactMap { match in
            guard let old = previousIndex[match.old.id], let new = currentIndex[match.new.id] else { return nil }
            return (old, new)
        }
    }
}
