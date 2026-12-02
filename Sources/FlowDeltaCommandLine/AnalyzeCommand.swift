@preconcurrency import ArgumentParser
import FlowDeltaCore
import Foundation

/// `flowdelta analyze`: analyzes two revisions, or reads a saved report, and writes the report in one or more
/// formats.
struct AnalyzeCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Explain how two revisions change source control and data flow.",
        discussion: """
        Exit status: 0 on success, 1 on an error while loading, analyzing or writing, 2 when a --fail-on \
        condition holds (after every output is written), and 64 on a usage error.
        """
    )

    @OptionGroup var repository: RepositoryOptions

    @OptionGroup var output: OutputOptions

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Read a report saved with --format json instead of analyzing revisions.",
            valueName: "file.json"
        )
    )
    var report: String?

    @OptionGroup var features: AnalyzeFeatureOptions

    @OptionGroup var gate: GateOptions

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Analyze up to this many files or functions at once (default: the number of processors).",
            valueName: "count"
        )
    )
    var jobs: Int?

    @Flag(name: .long, help: "Write each stage's wall time, in milliseconds, to standard error as one JSON object.")
    var timings = false

    @OptionGroup var revisions: RevisionArguments

    func validate() throws {
        if let jobs, jobs < 1 {
            throw ValidationError("--jobs must be at least 1.")
        }
        if report != nil {
            guard revisions.isEmpty else {
                throw ValidationError("--report reads a saved report, so it takes no revisions or working state flag.")
            }
            if output.writes(.codeqlRanges), output.formats.rangesRoot == nil {
                throw ValidationError("codeql-ranges from a saved --report needs --ranges-root.")
            }
        } else {
            _ = try revisions.spec()
        }
    }

    /// Resolves the outputs before loading the report, so outputs that name one file fail before any analysis. The
    /// gate is checked once every output is written, even when standard output was closed early.
    func run(context: CommandContext) throws {
        var timings = StageTimings()
        let writer = try OutputWriter(context: context, destinations: output.plannedOutputs.map(\.destination))
        let report = try loadReport(context: context, timings: &timings)
        let paths = try revisionPaths(for: report, context: context, timings: &timings)
        let outputs = try timings.measure("render") {
            try output.render(
                report,
                appendices: features.appendices(for: report),
                terminal: Terminal(context: context),
                paths: paths
            )
        }
        var standardOutputClosed = false
        do {
            try timings.measure("write") { try writer.write(outputs) }
        } catch OutputWriterError.brokenPipe {
            standardOutputClosed = true
        }
        let tripped = gate.trippedConditions(in: report, noise: output.noise)
        if !tripped.isEmpty {
            try? context.standardError.write(GateOptions.message(for: tripped))
        }
        if self.timings {
            try? context.standardError.write(timings.json())
        }
        if !tripped.isEmpty {
            throw ExitCode(2)
        }
        if standardOutputClosed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// Whether a progress line is drawn while analyzing: standard error is an interactive terminal, and the primary
    /// output does not go to standard output piped elsewhere, where a pager or another program may share the
    /// terminal.
    func drawsProgress(on terminal: Terminal) -> Bool {
        terminal.standardErrorShowsProgress && (output.output != nil || terminal.standardOutputIsTerminal)
    }

    /// The saved report `--report` names, or else a new analysis of the revisions.
    private func loadReport(context: CommandContext, timings: inout StageTimings) throws -> RevisionFlowDeltaReport {
        if let report {
            return try timings.measure("readReport") { try ReportLoader(context: context).load(report) }
        }
        let spec = try revisions.spec()
        let repositoryURL = repository.repositoryURL(in: context)
        let provider = context.makeRevisionProvider(context.environment)
        let comparison = try timings.measure("loadRevisions") {
            try CommandRunner.wait { try await provider.comparison(repositoryURL: repositoryURL, spec: spec) }
        }
        let analyzer = context.analyzer
        let maximumConcurrency = jobs ?? ProcessInfo.processInfo.activeProcessorCount
        let progress = drawsProgress(on: Terminal(context: context)) ? context.standardError : nil
        let (report, milestones) = try CommandRunner.wait {
            var milestones = AnalysisMilestones()
            var line = progress.map(ProgressLine.init(stream:))
            defer { line?.clear() }
            let events = analyzer.analysisEvents(for: comparison, maximumConcurrency: maximumConcurrency)
            for try await event in events {
                milestones.observe(event)
                line?.observe(event)
                if case let .finished(report) = event {
                    return (report, milestones)
                }
            }
            throw CancellationError()
        }
        timings.record(milestones)
        return report
    }
}
