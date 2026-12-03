import Foundation

/// Whether a run's results should fail it on their own, without a baseline.
///
/// A run fails when any dataset failed or any metric broke its own limit, such as the 2% noise-safety limit. A run in
/// which every dataset was skipped measured nothing, which gets its own exit code so that it cannot pass for a green
/// run.
public struct RunVerdict: Hashable, Sendable {
    /// A dataset failed or a metric broke its limit.
    public static let failureExitCode: Int32 = 1
    /// Every dataset was skipped, so nothing was measured.
    public static let nothingRanExitCode: Int32 = 2

    /// One line per failed dataset and per metric over its limit.
    public let failures: [String]
    public let nothingRan: Bool

    public init(_ results: BenchResults) {
        var failures: [String] = []
        for id in results.datasets.keys.sorted() {
            guard let result = results.datasets[id] else { continue }
            if result.status == .failed {
                failures.append("\(id) failed: \(result.message ?? "no reason given")")
            }
            for name in result.metrics.keys.sorted() {
                guard let metric = result.metrics[name], metric.exceedsLimit else { continue }
                failures.append("\(id) \(name) = \(metric.value) breaks its limit \(metric.limit ?? 0)")
            }
        }
        self.failures = failures
        nothingRan = results.datasets.values.allSatisfy { $0.status == .skipped }
    }

    /// 0 when the run passes, or the code that says why it does not.
    public func exitCode(allowSkipped: Bool) -> Int32 {
        if !failures.isEmpty {
            return Self.failureExitCode
        }
        return nothingRan && !allowSkipped ? Self.nothingRanExitCode : 0
    }
}
