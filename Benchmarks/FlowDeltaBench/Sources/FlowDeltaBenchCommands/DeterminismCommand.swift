import ArgumentParser
import FlowDeltaBenchKit
import Foundation

/// `flowdelta-bench determinism`: compares FlowDelta's JSON across processes.
struct DeterminismCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "determinism",
        abstract: "Analyze a sample in several processes and compare the JSON digests.",
        discussion: """
        Each run is a separate flowdelta-bench process, so Swift's per-process hash seed differs between them. The \
        command exits non-zero when any sample's FlowDelta JSON differs between runs.
        """
    )

    @Option(help: "How many processes to run (at least 2).")
    var runs = 3

    @Option(help: "Sample only this dataset.")
    var dataset: String?

    @Option(help: "How many comparisons to take from each dataset.")
    var sample = 10

    @Option(help: "The flowdelta-bench executable to run. Defaults to this one.")
    var executable: String?

    @OptionGroup var locations: LocationOptions

    func validate() throws {
        guard runs >= 2 else {
            throw ValidationError("--runs must be at least 2")
        }
        guard sample >= 1 else {
            throw ValidationError("--sample must be at least 1")
        }
    }

    func run() async throws {
        var arguments = [
            "--manifest", locations.manifestURL.path, "--data-dir", locations.dataURL.path, "--sample", "\(sample)"
        ]
        if let dataset {
            arguments += ["--dataset", dataset]
        }
        if let repository = locations.repositoryURL() {
            arguments += ["--repository", repository.path]
        }
        let report = try DeterminismCheck.run(executable: executableURL(), arguments: arguments, runs: runs)
        print(report.summary(), terminator: "")
        if !report.isDeterministic || report.samples == 0 {
            if report.samples == 0 {
                StandardError.print("No samples: fetch a dataset or point --data-dir at Fixtures/synthetic.")
            }
            throw ExitCode.failure
        }
    }

    private func executableURL() -> URL {
        if let executable {
            return URL(fileURLWithPath: executable).standardizedFileURL
        }
        let path = CommandLine.arguments.first ?? "flowdelta-bench"
        let url = URL(fileURLWithPath: path)
        if path.contains("/") {
            return url.standardizedFileURL
        }
        return ProcessRunner.locate(path) ?? url
    }
}

/// `flowdelta-bench digest`: the child process of `determinism`.
struct DigestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "digest",
        abstract: "Print the SHA-256 of FlowDelta's JSON for each sampled comparison.",
        shouldDisplay: false
    )

    @Option(help: "Sample only this dataset.")
    var dataset: String?

    @Option(help: "How many comparisons to take from each dataset.")
    var sample = 10

    @OptionGroup var locations: LocationOptions

    func run() async throws {
        let context = locations.context(verbose: false)
        let runner = try BenchRunner(manifest: locations.loadManifest(), context: context)
        let samples = try await runner.samples(datasetID: dataset, limit: sample)
        let digests = try DeterminismCheck.digests(of: samples, limits: context.limits)
        try FileHandle.standardOutput.write(DeterminismCheck.encode(digests))
    }
}
