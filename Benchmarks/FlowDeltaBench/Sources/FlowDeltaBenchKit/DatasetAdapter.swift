import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation

/// What adapters need to find their data and analyze it.
public struct BenchContext: Sendable {
    /// Analyzes one comparison; tests replace it to make analyses fail.
    public typealias Analyze = @Sendable (RevisionComparison, AnalysisLimits) throws -> RevisionFlowDeltaReport

    /// The directory datasets were fetched into, or the fixture directory, which has the same layout.
    public let dataDirectory: URL
    /// The repository whose history `repository-history` datasets read, or nil when there is none.
    public let repositoryRoot: URL?
    public let limits: AnalysisLimits
    /// The most cases each dataset scores, or nil for all of them.
    public let caseLimit: Int?
    public let log: @Sendable (String) -> Void
    public let analyze: Analyze

    public init(
        dataDirectory: URL,
        repositoryRoot: URL? = nil,
        limits: AnalysisLimits = .default,
        caseLimit: Int? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in },
        analyze: @escaping Analyze = { try FlowDeltaAnalyzer().analyze($0, limits: $1) }
    ) {
        self.dataDirectory = dataDirectory
        self.repositoryRoot = repositoryRoot
        self.limits = limits
        self.caseLimit = caseLimit
        self.log = log
        self.analyze = analyze
    }

    public func layout(for dataset: DatasetEntry) -> DatasetLayout {
        DatasetLayout(dataDirectory: dataDirectory, datasetID: dataset.id)
    }

    /// The first `caseLimit` elements of `cases`.
    func limited<Element>(_ cases: [Element]) -> [Element] {
        guard let caseLimit else { return cases }
        return Array(cases.prefix(max(0, caseLimit)))
    }
}

/// One comparison that the determinism check analyzes in several processes.
public struct BenchSample: Sendable {
    public let id: String
    public let comparison: RevisionComparison

    public init(id: String, comparison: RevisionComparison) {
        self.id = id
        self.comparison = comparison
    }
}

/// Turns one dataset into metrics.
public protocol DatasetAdapter: Sendable {
    /// Scores the dataset. Throws only for failures that make the whole dataset unusable; a case that fails to
    /// analyze is counted instead.
    func run(_ dataset: DatasetEntry, context: BenchContext) async throws -> DatasetResult

    /// Up to `limit` comparisons for the determinism check, in a stable order. Datasets without revision
    /// comparisons return none.
    func samples(_ dataset: DatasetEntry, context: BenchContext, limit: Int) async throws -> [BenchSample]
}

/// Analyzes comparisons and records the size of each function's edit script, the time each analysis took and how
/// many analyses failed.
struct AnalysisRecorder {
    /// The largest share of cases whose analysis may fail before the run fails: a failed case drops out of rates
    /// that ignore it, so a crash must not pass for an improvement.
    static let errorRateLimit = 0.01

    private(set) var editOperations: [Double] = []
    private(set) var milliseconds: [Double] = []
    private(set) var attempts = 0
    private(set) var errors = 0
    let context: BenchContext

    /// The report for `comparison`, or nil after counting an error when it cannot be analyzed.
    mutating func analyze(_ comparison: RevisionComparison) -> RevisionFlowDeltaReport? {
        let clock = ContinuousClock()
        let start = clock.now
        attempts += 1
        guard let report = try? context.analyze(comparison, context.limits) else {
            errors += 1
            return nil
        }
        let elapsed = start.duration(to: clock.now)
        milliseconds.append(Double(elapsed.components.seconds) * 1000
            + Double(elapsed.components.attoseconds) / 1e15)
        for function in report.functionDeltas {
            if let script = function.editScript {
                editOperations.append(Double(script.operations.count))
            }
        }
        return report
    }

    /// Edit-script sizes, gated relative to the baseline because they are deterministic, and wall times, which
    /// are reported but never gated.
    func metrics() -> [String: BenchMetric] {
        var metrics: [String: BenchMetric] = [:]
        if attempts > 0 {
            metrics["analysis.errorRate"] = .rate(
                Double(errors) / Double(attempts),
                direction: .lowerIsBetter,
                limit: Self.errorRateLimit,
                summary: "share of cases FlowDelta failed to analyze"
            )
        }
        if let sizes = DistributionSummary(editOperations) {
            metrics["editScript.meanOperations"] = .relative(
                sizes.mean,
                direction: .lowerIsBetter,
                summary: "mean GumTree edit operations per changed function"
            )
            metrics["editScript.p95Operations"] = .informational(
                sizes.percentile95,
                direction: .lowerIsBetter,
                summary: "95th percentile of edit operations per changed function"
            )
        }
        if let times = DistributionSummary(milliseconds) {
            metrics["analysis.meanMilliseconds"] = .informational(
                times.mean,
                direction: .lowerIsBetter,
                summary: "mean wall time to analyze one case"
            )
            metrics["analysis.p95Milliseconds"] = .informational(
                times.percentile95,
                direction: .lowerIsBetter,
                summary: "95th percentile wall time to analyze one case"
            )
        }
        return metrics
    }
}

extension RevisionComparison {
    /// A comparison of one file's old and new text.
    static func single(path: String, language: SourceLanguage, old: String?, new: String?) -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: old.map { SourceSnapshot(path: path, revision: base, language: language, text: $0) },
            new: new.map { SourceSnapshot(path: path, revision: target, language: language, text: $0) }
        )])
    }
}
