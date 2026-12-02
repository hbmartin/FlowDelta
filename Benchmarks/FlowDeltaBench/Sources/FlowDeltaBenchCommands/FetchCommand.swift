import ArgumentParser
import FlowDeltaBenchKit
import Foundation

/// `flowdelta-bench fetch`: downloads pinned datasets.
struct FetchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fetch",
        abstract: "Download pinned dataset archives into the data directory.",
        discussion: """
        Every download is checked against the SHA-256 in datasets.json and refused on a mismatch. Archives are \
        untrusted data: they are extracted into fresh directories, refused if they contain links or paths that \
        leave the destination, and never run. Nothing fetched is committed.
        """
    )

    @Flag(name: .customLong("allow-network"), help: "Allow downloading. Without it, fetch refuses to run.")
    var allowNetwork = false

    @Option(help: "Fetch only this dataset.")
    var dataset: String?

    @OptionGroup var locations: LocationOptions

    func validate() throws {
        guard allowNetwork else {
            throw ValidationError(FetchError.networkNotAllowed.description)
        }
    }

    func run() async throws {
        let manifest = try locations.loadManifest()
        let datasets = try manifest.datasets(matching: dataset)
        let fetcher = DatasetFetcher(dataDirectory: locations.dataURL) { StandardError.print($0) }
        let outcomes = try await fetcher.fetch(datasets, allowNetwork: allowNetwork)
        for outcome in outcomes {
            let note = outcome.message.map { ": \($0)" } ?? ""
            print("\(outcome.dataset)\t\(outcome.status.rawValue)\(note)")
        }
    }
}
