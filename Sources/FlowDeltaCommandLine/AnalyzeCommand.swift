@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport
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

    @OptionGroup var scip: SCIPOptions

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

    /// Resolves the outputs and the CodeQL source root before loading the report, so outputs that name one file and
    /// a repository without a root fail before any analysis. The gate is checked once every output is written, even
    /// when standard output was closed early.
    func run(context: CommandContext) throws {
        var timings = StageTimings()
        let writer = try OutputWriter(context: context, destinations: output.plannedOutputs.map(\.destination))
        let listsRanges = output.plannedOutputs.contains(where: \.format.listsRanges)
        let sourceRoot = try listsRanges
            ? timings.measure("changedPaths") { try self.sourceRoot(context: context) }
            : nil
        let loaded = try loadReport(context: context, timings: &timings)
        let report = try scip.isEmpty
            ? loaded
            : timings.measure("scip") { try scip.enriching(loaded, context: context) }
        let paths = try listsRanges
            ? timings.measure("changedPaths") {
                try revisionPaths(for: report, sourceRoot: sourceRoot, context: context)
            }
            : RevisionPaths(sourceRoot: sourceRoot)
        let outputs = try timings.measure("render") {
            try output.render(
                report,
                appendices: features.appendices(for: report, noise: output.noise, context: context),
                terminal: Terminal(context: context),
                paths: paths
            )
        }
        let standardOutputClosed = try timings.measure("write") {
            try write(outputs, with: writer, context: context)
        }
        let error = report.diagnostics.first { $0.severity == .error }
            ?? report.files.lazy.flatMap(\.diagnostics).first { $0.severity == .error }
        let tripped = error == nil ? gate.trippedConditions(in: report, noise: output.noise) : []
        if let error {
            let location = error.path.map { " in \($0)" } ?? ""
            let message = "Analysis failed\(location): \(error.message)"
            try? context.standardError.write(TextTable.escapingControlCharacters(message) + "\n")
        }
        if !tripped.isEmpty {
            try? context.standardError.write(GateOptions.message(for: tripped))
        }
        if self.timings {
            try? context.standardError.write(timings.json())
        }
        if error != nil {
            throw ExitCode(1)
        }
        if !tripped.isEmpty {
            throw ExitCode(2)
        }
        if standardOutputClosed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// Writes `outputs` in `OutputWriter`'s order: replaced files, then files written in place such as FIFOs, then
    /// standard output. Returns whether standard output's reader left before reading everything, which ends a run
    /// cleanly. A reader leaving a file written in place is a write error that names the file.
    private func write(_ outputs: [RenderedOutput], with writer: OutputWriter, context: CommandContext) throws -> Bool {
        var replaced: [RenderedOutput] = []
        var inPlace: [(output: RenderedOutput, path: String)] = []
        var standard: [RenderedOutput] = []
        for rendered in outputs {
            switch rendered.destination {
            case .standardOutput:
                standard.append(rendered)
            case let .file(path):
                if (try? OutputTarget(path: path, url: context.fileURL(path)))?.writesInPlace == true {
                    inPlace.append((rendered, path))
                } else {
                    replaced.append(rendered)
                }
            }
        }
        try writer.write(replaced)
        for (rendered, path) in inPlace {
            do {
                try writer.write([rendered])
            } catch OutputWriterError.brokenPipe {
                throw OutputWriterError.fileWriteFailed(path: path, reason: "Its reader closed it before reading all.")
            }
        }
        do {
            try writer.write(standard)
        } catch OutputWriterError.brokenPipe {
            return true
        }
        return false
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
            return try timings.measure("readReport") {
                try ReportLoader(context: context).load(
                    report,
                    allowingSummary: output.rendersFromSummary && !features.paths && features.coverage.coverage.isEmpty
                        && scip.isEmpty
                )
            }
        }
        let spec = try revisions.spec()
        let repositoryURL = repository.repositoryURL(in: context)
        let provider = context.makeRevisionProvider(context.environment)
        let comparison = try timings.measure("loadRevisions") {
            try CommandRunner.wait { try await provider.comparison(repositoryURL: repositoryURL, spec: spec) }
        }
        let analyzer = context.analyzer
        let startAnalysis = context.startAnalysis
        let maximumConcurrency = jobs ?? ProcessInfo.processInfo.activeProcessorCount
        let terminal = Terminal(context: context)
        let progress = drawsProgress(on: terminal) ? context.standardError : nil
        let progressColumns = terminal.standardErrorWidth
        let (report, milestones) = try CommandRunner.wait {
            var milestones = AnalysisMilestones()
            var line = progress.map { ProgressLine(stream: $0, columns: progressColumns) }
            defer { line?.clear() }
            let events = startAnalysis(analyzer, comparison, maximumConcurrency)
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
