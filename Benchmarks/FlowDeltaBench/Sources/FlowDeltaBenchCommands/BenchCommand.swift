import ArgumentParser
import FlowDeltaBenchKit
import Foundation

/// The `flowdelta-bench` root command.
public struct BenchCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "flowdelta-bench",
        abstract: "Measure FlowDelta's accuracy and speed on public datasets.",
        discussion: """
        Datasets, their pinned checksums and their licenses are listed in datasets.json. fetch downloads them into
        .data (never committed), run scores them, compare checks results against a baseline, and determinism checks
        that separate processes produce identical JSON. Paths default to the current directory, so run the tool
        from Benchmarks/FlowDeltaBench.
        """,
        subcommands: [
            FetchCommand.self,
            RunCommand.self,
            CompareCommand.self,
            DeterminismCommand.self,
            DigestCommand.self
        ]
    )

    public init() {}

    /// Parses the process arguments and runs the chosen subcommand, awaiting the asynchronous ones. It stands in for
    /// `main()`, which an executable's top-level code would resolve to the synchronous overload.
    public static func runMain(_ arguments: [String]? = nil) async {
        do {
            var command = try parseAsRoot(arguments)
            if var asyncCommand = command as? any AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            exit(withError: error)
        }
    }
}

/// Where the manifest, the data and the repository are.
struct LocationOptions: ParsableArguments {
    @Option(help: "The dataset manifest.")
    var manifest = BenchPaths.manifest

    @Option(name: .customLong("data-dir"), help: "The directory datasets are fetched into and read from.")
    var dataDirectory = BenchPaths.data

    @Option(
        help: """
        The git repository whose history the tangle dataset reads. Defaults to the repository that holds the \
        manifest.
        """
    )
    var repository: String?

    var manifestURL: URL {
        URL(fileURLWithPath: manifest).standardizedFileURL
    }

    var dataURL: URL {
        URL(fileURLWithPath: dataDirectory, isDirectory: true).standardizedFileURL
    }

    func loadManifest() throws -> BenchManifest {
        let manifest = try BenchManifest.load(from: manifestURL)
        try manifest.validate()
        return manifest
    }

    func repositoryURL() -> URL? {
        if let repository {
            return URL(fileURLWithPath: repository, isDirectory: true).standardizedFileURL
        }
        return RepositoryLocator.topLevel(containing: manifestURL.deletingLastPathComponent())
    }

    func context(caseLimit: Int? = nil, verbose: Bool = true) -> BenchContext {
        let log: @Sendable (String) -> Void = if verbose {
            { StandardError.print($0) }
        } else {
            { _ in }
        }
        return BenchContext(dataDirectory: dataURL, repositoryRoot: repositoryURL(), caseLimit: caseLimit, log: log)
    }
}

/// Writes progress and summaries to standard error, keeping standard output for results.
enum StandardError {
    static func print(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
