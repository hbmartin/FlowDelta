import FlowDeltaCore

extension FlowInterdiffAnalyzer {
    /// The callables of each base to match across iterations, or nil when the reports share a base.
    ///
    /// With `upstream`, the comparison from the previous base to the new one, they are the callables on each side of
    /// its files that hold a candidate's base: exactly what the upstream change touched there, including a renamed
    /// file. Without it they come from the files whose base both reports have, so a file renamed upstream is not
    /// followed: the reports alone cannot tell a renamed file from two files that each iteration changed.
    static func baseCallables(
        previous: (report: RevisionFlowDeltaReport, sources: [FlowInterdiffSource]),
        current: (report: RevisionFlowDeltaReport, sources: [FlowInterdiffSource]),
        upstream: RevisionComparison?,
        limits: AnalysisLimits
    ) throws -> BaseCallables? {
        guard previous.report.base != current.report.base else { return nil }
        guard let upstream else { return sharedBaseCallables(previous.report, current.report) }
        let paths = Set((previous.sources + current.sources).compactMap { $0.change.old.map { ExactPath($0.path) } })
        let analyzer = SourceAnalyzer()
        var previousCallables: [SourceEntity] = []
        var currentCallables: [SourceEntity] = []
        for file in upstream.files
            where [file.old?.path, file.new?.path].contains(where: { $0.map { paths.contains(ExactPath($0)) } == true })
        {
            try Task.checkCancellation()
            previousCallables += try callables(of: file.old, analyzer: analyzer, limits: limits)
            currentCallables += try callables(of: file.new, analyzer: analyzer, limits: limits)
        }
        return BaseCallables(previous: unique(previousCallables), current: unique(currentCallables))
    }

    /// The callables of the files whose base both reports have, on each report's base side.
    private static func sharedBaseCallables(
        _ previous: RevisionFlowDeltaReport,
        _ current: RevisionFlowDeltaReport
    ) -> BaseCallables {
        let basePaths = { (report: RevisionFlowDeltaReport) in
            Set(report.files.compactMap { $0.comparison.old.map { ExactPath($0.path) } })
        }
        let shared = basePaths(previous).intersection(basePaths(current))
        let callables = { (report: RevisionFlowDeltaReport) in
            unique(report.files
                .filter { $0.comparison.old.map { shared.contains(ExactPath($0.path)) } == true }
                .flatMap { $0.entityChanges.compactMap(\.old) })
        }
        return BaseCallables(previous: callables(previous), current: callables(current))
    }

    /// The callables of one side of an upstream file, or none when the side is missing or does not parse.
    private static func callables(
        of snapshot: SourceSnapshot?,
        analyzer: SourceAnalyzer,
        limits: AnalysisLimits
    ) throws -> [SourceEntity] {
        guard let snapshot else { return [] }
        do {
            return try analyzer.parse(snapshot, limits: limits).entities
        } catch let error where !(error is CancellationError) {
            return []
        }
    }

    /// The callables among `entities`, each ID once, in their first order.
    private static func unique(_ entities: [SourceEntity]) -> [SourceEntity] {
        var seen: Set<StableID> = []
        return entities.filter { SourceAnalyzer.supportsFlow($0.kind) && seen.insert($0.id).inserted }
    }
}
