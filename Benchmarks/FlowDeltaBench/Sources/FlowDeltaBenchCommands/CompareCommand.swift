import ArgumentParser
import FlowDeltaBenchKit
import Foundation

/// `flowdelta-bench compare`: checks results against a baseline.
struct CompareCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "compare",
        abstract: "Exit non-zero when a metric dropped by more than the tolerance.",
        discussion: """
        Rates fail when they drop by more than the tolerance; deterministic sizes fail when they grow by more than \
        the tolerance as a share of the baseline; wall times are reported but never fail. A gated metric missing \
        from the results fails, and so does a metric that breaks its own limit.
        """
    )

    @Argument(help: "The baseline results JSON.")
    var baseline: String

    @Argument(help: "The new results JSON.")
    var results: String

    @Option(help: "The largest allowed drop.")
    var tolerance = 0.02

    @Option(help: "Compare only this dataset, as after `run --dataset`.")
    var dataset: String?

    func validate() throws {
        guard tolerance >= 0, tolerance.isFinite else {
            throw ValidationError("--tolerance must be a non-negative number")
        }
    }

    func run() async throws {
        let baseline = try BenchResults.decode(from: Data(contentsOf: URL(fileURLWithPath: baseline)))
        let current = try BenchResults.decode(from: Data(contentsOf: URL(fileURLWithPath: results)))
        let comparison = BenchComparator.compare(
            baseline: baseline,
            current: current,
            tolerance: tolerance,
            datasets: dataset.map { [$0] }
        )
        if let dataset, comparison.verdicts.isEmpty {
            StandardError.print("FAILED: neither file has metrics for dataset \(dataset)")
            throw ExitCode.failure
        }
        print(comparison.report(), terminator: "")
        if comparison.failed {
            throw ExitCode.failure
        }
    }
}
