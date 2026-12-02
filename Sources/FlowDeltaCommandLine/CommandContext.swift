@preconcurrency import ArgumentParser
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaGit
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Everything a command reads from or writes to its process: the environment, the current directory, standard
/// output and standard error, and the services that load and analyze revisions. Tests run commands in this process
/// with their own context.
package struct CommandContext: Sendable {
    /// The environment git runs with.
    package var environment: [String: String]
    /// The directory relative paths on the command line resolve against.
    package var currentDirectoryURL: URL
    package var standardOutput: CommandOutputStream
    package var standardError: CommandOutputStream
    /// Whether standard output is a terminal.
    package var standardOutputIsTerminal: Bool
    /// Whether standard error is a terminal.
    package var standardErrorIsTerminal = false
    /// The width in columns of the terminal standard output writes to, or nil when it is not a terminal or reports
    /// no width.
    package var standardOutputColumns: Int?
    /// The width in columns of the terminal standard error writes to, or nil when it is not a terminal or reports
    /// no width.
    package var standardErrorColumns: Int?
    /// Makes the provider that loads revisions, given ``environment``.
    package var makeRevisionProvider: @Sendable ([String: String]) -> any RevisionSpecProvider
    package var analyzer: FlowDeltaAnalyzer
    /// Starts the streamed analysis of a comparison with ``analyzer``, running at most the given number of files or
    /// functions at once. Tests replace it to see how a command analyzes.
    package var startAnalysis: @Sendable (
        FlowDeltaAnalyzer,
        RevisionComparison,
        _ maximumConcurrency: Int
    ) -> AsyncThrowingStream<FlowDeltaAnalysisEvent, any Error> = { analyzer, comparison, maximumConcurrency in
        analyzer.analysisEvents(for: comparison, maximumConcurrency: maximumConcurrency)
    }

    package init(
        environment: [String: String],
        currentDirectoryURL: URL,
        standardOutput: CommandOutputStream,
        standardError: CommandOutputStream,
        standardOutputIsTerminal: Bool = false,
        makeRevisionProvider: @escaping @Sendable ([String: String]) -> any RevisionSpecProvider = {
            GitCLIRevisionProvider(environment: $0)
        },
        analyzer: FlowDeltaAnalyzer = FlowDeltaAnalyzer()
    ) {
        self.environment = environment
        self.currentDirectoryURL = currentDirectoryURL
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.standardOutputIsTerminal = standardOutputIsTerminal
        self.makeRevisionProvider = makeRevisionProvider
        self.analyzer = analyzer
    }

    /// This process's environment, current directory and standard streams.
    package static func live() -> CommandContext {
        var context = CommandContext(
            environment: ProcessInfo.processInfo.environment,
            currentDirectoryURL: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
            standardOutput: .fileDescriptor(STDOUT_FILENO),
            standardError: .fileDescriptor(STDERR_FILENO),
            standardOutputIsTerminal: isatty(STDOUT_FILENO) != 0
        )
        context.standardErrorIsTerminal = isatty(STDERR_FILENO) != 0
        context.standardOutputColumns = Terminal.columns(of: STDOUT_FILENO)
        context.standardErrorColumns = Terminal.columns(of: STDERR_FILENO)
        return context
    }

    /// The file URL `path` names. A leading `~` or `~/` stands for the `HOME` directory, as a shell would expand it
    /// had it not been quoted or joined to an option (`--emit json=~/report.json`), and a relative path resolves
    /// against ``currentDirectoryURL``.
    func fileURL(_ path: String, isDirectory: Bool = false) -> URL {
        URL(fileURLWithPath: expandingTilde(in: path), isDirectory: isDirectory, relativeTo: currentDirectoryURL)
            .absoluteURL
            .standardizedFileURL
    }

    /// `path` with a leading `~` or `~/` replaced by the `HOME` directory, when it is set. `~user` is left alone.
    private func expandingTilde(in path: String) -> String {
        guard path == "~" || path.hasPrefix("~/"), let home = environment["HOME"], !home.isEmpty else { return path }
        return home + path.dropFirst()
    }
}

/// A stream a command writes text to, such as standard output.
package struct CommandOutputStream: Sendable {
    private let writeData: @Sendable (Data) throws -> Void

    package init(_ write: @escaping @Sendable (Data) throws -> Void) {
        writeData = write
    }

    package func write(_ data: Data) throws {
        try writeData(data)
    }

    package func write(_ text: String) throws {
        try write(Data(text.utf8))
    }

    /// Writes to an open file descriptor. A reader that closed its end, as `head` does once it has read enough,
    /// makes a write throw ``OutputWriterError/brokenPipe`` instead of stopping the process with `SIGPIPE`.
    package static func fileDescriptor(_ descriptor: Int32) -> CommandOutputStream {
        CommandOutputStream { data in
            try FileDescriptorWriter.write(data, to: descriptor)
        }
    }
}

/// A command that runs with a ``CommandContext``. ``CommandRunner`` passes its context; ArgumentParser's own
/// `main()` runs it with this process's.
protocol ContextualCommand: ParsableCommand {
    func run(context: CommandContext) throws
}

extension ContextualCommand {
    mutating func run() throws {
        try run(context: .live())
    }
}
