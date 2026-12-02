import ArgumentParser
import FlowDeltaBenchKit
import Foundation

/// `flowdelta-bench run`: scores the datasets.
struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run FlowDelta on the fetched datasets and write their metrics.",
        discussion: """
        A dataset that is a stub, was not fetched, or whose repository history is missing is recorded as skipped \
        with the reason. Point --data-dir at Fixtures/synthetic to run the committed synthetic dataset offline.

        The results are written in every case. The command then exits 1 when a dataset failed or a metric broke \
        its own limit (such as the 2% noise-safety limit), and 2 when every dataset was skipped, unless \
        --allow-skipped is passed.
        """
    )

    @Option(help: "Run only this dataset.")
    var dataset: String?

    @Option(help: "Write the results JSON here instead of standard output.")
    var output: String?

    @Option(help: "Score at most this many cases per dataset, for a quick run.")
    var limit: Int?

    @Flag(help: "Exit 0 even when every dataset was skipped, as on a machine without fetched data.")
    var allowSkipped = false

    @OptionGroup var locations: LocationOptions

    func validate() throws {
        if let limit, limit < 1 {
            throw ValidationError("--limit must be at least 1")
        }
    }

    func run() async throws {
        let manifest = try locations.loadManifest()
        _ = try manifest.datasets(matching: dataset)
        let runner = BenchRunner(manifest: manifest, context: locations.context(caseLimit: limit))
        let results = await runner.run(datasetID: dataset)
        let data = try results.encoded()
        if let output {
            try data.write(to: URL(fileURLWithPath: output))
            StandardError.print("Wrote \(output)")
        } else {
            FileHandle.standardOutput.write(data)
        }
        StandardError.print(ResultsSummary.text(results))

        let verdict = RunVerdict(results)
        for failure in verdict.failures {
            StandardError.print("FAILED: \(failure)")
        }
        let code = verdict.exitCode(allowSkipped: allowSkipped)
        if code == RunVerdict.nothingRanExitCode {
            StandardError.print("FAILED: every dataset was skipped, so nothing was measured; fetch the datasets, or "
                + "pass --allow-skipped")
        }
        if code != 0 {
            throw ExitCode(code)
        }
    }
}

/// A short, human-readable view of results.
enum ResultsSummary {
    static func text(_ results: BenchResults) -> String {
        var lines: [String] = []
        for id in results.datasets.keys.sorted() {
            guard let result = results.datasets[id] else { continue }
            lines.append("\(id): \(result.status.rawValue)\(result.message.map { " - \($0)" } ?? "")")
            for metric in result.metrics.keys.sorted() {
                guard let value = result.metrics[metric] else { continue }
                let flag = value.exceedsLimit ? "  (breaks its limit \(value.limit ?? 0))" : ""
                lines.append("  \(metric) = \(String(format: "%.4f", value.value))\(flag)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
