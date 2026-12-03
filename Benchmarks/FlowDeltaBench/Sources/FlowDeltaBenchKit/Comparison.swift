import Foundation

/// How one metric compares with the baseline.
public struct MetricVerdict: Hashable, Sendable {
    public enum Outcome: String, Hashable, Sendable {
        /// Within the tolerance of the baseline.
        case unchanged
        /// Better than the baseline by more than the tolerance; consider updating the baseline.
        case improved
        /// Worse than the baseline by more than the tolerance.
        case regressed
        /// The baseline gates the metric, but the results do not have it.
        case missing
        /// The value breaks the metric's own limit.
        case limitExceeded
        /// Not gated.
        case informational
        /// Only the results have the metric.
        case new
    }

    public let dataset: String
    public let metric: String
    public let baseline: Double?
    public let current: Double?
    public let outcome: Outcome

    public var fails: Bool {
        [.regressed, .missing, .limitExceeded].contains(outcome)
    }
}

/// Every metric's verdict, sorted by dataset and metric.
public struct BenchComparison: Hashable, Sendable {
    public let tolerance: Double
    public let verdicts: [MetricVerdict]

    public var failed: Bool {
        verdicts.contains(where: \.fails)
    }

    /// A plain-text table of the verdicts, one row per metric, with a summary line.
    public func report() -> String {
        var lines = ["dataset\tmetric\tbaseline\tcurrent\toutcome"]
        for verdict in verdicts {
            lines.append([
                verdict.dataset,
                verdict.metric,
                Self.format(verdict.baseline),
                Self.format(verdict.current),
                verdict.outcome.rawValue
            ].joined(separator: "\t"))
        }
        let failures = verdicts.count(where: \.fails)
        lines.append(failures == 0
            ? "OK: no metric dropped by more than \(tolerance)."
            : "FAILED: \(failures) metric(s) regressed, went missing or broke a limit (tolerance \(tolerance)).")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func format(_ value: Double?) -> String {
        guard let value else { return "-" }
        return String(format: "%.4f", value)
    }
}

/// Compares results with a baseline.
public enum BenchComparator {
    /// Differences this small are rounding, not change.
    static let epsilon = 1e-9

    /// Compares every metric of every dataset in either file, or only of `datasets` when given, as for a run of
    /// one dataset, whose results lack the others.
    public static func compare(
        baseline: BenchResults,
        current: BenchResults,
        tolerance: Double,
        datasets only: Set<String>? = nil
    ) -> BenchComparison {
        var verdicts: [MetricVerdict] = []
        let datasets = Set(baseline.datasets.keys).union(current.datasets.keys)
            .filter { only?.contains($0) ?? true }
            .sorted()
        for dataset in datasets {
            let old = baseline.datasets[dataset]?.metrics ?? [:]
            let new = current.datasets[dataset]?.metrics ?? [:]
            for metric in Set(old.keys).union(new.keys).sorted() {
                let outcome = outcome(of: old[metric], new[metric], tolerance: tolerance)
                verdicts.append(MetricVerdict(
                    dataset: dataset,
                    metric: metric,
                    baseline: old[metric]?.value,
                    current: new[metric]?.value,
                    outcome: outcome
                ))
            }
        }
        return BenchComparison(tolerance: tolerance, verdicts: verdicts)
    }

    private static func outcome(
        of baseline: BenchMetric?,
        _ current: BenchMetric?,
        tolerance: Double
    ) -> MetricVerdict.Outcome {
        guard let current else {
            // `Gate.none` is spelled out: `baseline?.gate == .none` would compare with a nil optional.
            return baseline?.gate == BenchMetric.Gate.none ? .informational : .missing
        }
        if current.exceedsLimit {
            return .limitExceeded
        }
        guard let baseline else { return .new }
        guard current.gate != .none, baseline.gate != .none else { return .informational }
        // Positive when the value got worse.
        var worsening = current.value - baseline.value
        if current.direction == .higherIsBetter {
            worsening = -worsening
        }
        if current.gate == .relative {
            worsening = relativeChange(worsening, of: baseline.value)
        }
        if worsening > tolerance + epsilon {
            return .regressed
        }
        if -worsening > tolerance + epsilon {
            return .improved
        }
        return .unchanged
    }

    /// `change` as a share of `baseline`; any change from a zero baseline is infinitely large.
    private static func relativeChange(_ change: Double, of baseline: Double) -> Double {
        let scale = abs(baseline)
        if scale > epsilon {
            return change / scale
        }
        if abs(change) <= epsilon {
            return 0
        }
        return change > 0 ? .infinity : -.infinity
    }
}
