@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// The report a feature subcommand reads: a saved `--report`, or a new analysis of the revisions `analyze` takes.
struct FeatureReportOptions: ParsableArguments {
    @OptionGroup var repository: RepositoryOptions

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Read a report saved with flowdelta --format json instead of analyzing revisions.",
            valueName: "file.json"
        )
    )
    var report: String?

    @OptionGroup var analysis: AnalysisOptions

    @OptionGroup var revisions: RevisionArguments

    func validate() throws {
        if report != nil {
            guard revisions.isEmpty else {
                throw ValidationError("--report reads a saved report, so it takes no revisions or working state flag.")
            }
        } else {
            _ = try revisions.spec()
        }
    }

    /// The saved report `--report` names, or else a new analysis of the revisions. A progress line is drawn only
    /// when the command writes to a file (`writesToFile`) or to a terminal, so no pager or other program reading
    /// standard output shares the terminal with it.
    func load(context: CommandContext, writesToFile: Bool) throws -> RevisionFlowDeltaReport {
        if let report {
            return try ReportLoader(context: context).load(report)
        }
        return try analysis.analyze(
            revisions.spec(),
            in: repository.repositoryURL(in: context),
            context: context,
            writesToFile: writesToFile
        )
    }
}

/// How a feature subcommand analyzes revisions: `--jobs`.
struct AnalysisOptions: ParsableArguments {
    @Option(
        name: .long,
        help: ArgumentHelp(
            "Analyze up to this many files or functions at once (default: the number of processors).",
            valueName: "count"
        )
    )
    var jobs: Int?

    func validate() throws {
        if let jobs, jobs < 1 {
            throw ValidationError("--jobs must be at least 1.")
        }
    }

    /// The most files or functions analyzed at once.
    var maximumConcurrency: Int {
        jobs ?? ProcessInfo.processInfo.activeProcessorCount
    }

    /// Loads the comparison `spec` names in the repository at `repositoryURL` and analyzes it with the context's
    /// analyzer, as `analyze` does. A progress line is drawn on an interactive standard error while the output goes
    /// to a file or a terminal.
    func analyze(
        _ spec: RevisionSpec,
        in repositoryURL: URL,
        context: CommandContext,
        writesToFile: Bool
    ) throws -> RevisionFlowDeltaReport {
        let provider = context.makeRevisionProvider(context.environment)
        let comparison = try CommandRunner.wait {
            try await provider.comparison(repositoryURL: repositoryURL, spec: spec)
        }
        let analyzer = context.analyzer
        let startAnalysis = context.startAnalysis
        let maximumConcurrency = maximumConcurrency
        let terminal = Terminal(context: context)
        let drawsProgress = terminal.standardErrorShowsProgress && (writesToFile || terminal.standardOutputIsTerminal)
        let progress = drawsProgress ? context.standardError : nil
        let progressColumns = terminal.standardErrorWidth
        return try CommandRunner.wait {
            var line = progress.map { ProgressLine(stream: $0, columns: progressColumns) }
            defer { line?.clear() }
            for try await event in startAnalysis(analyzer, comparison, maximumConcurrency) {
                line?.observe(event)
                if case let .finished(report) = event {
                    return report
                }
            }
            throw CancellationError()
        }
    }
}

extension Sequence<AnalysisDiagnostic> {
    /// The first error among the diagnostics, as `analyze` prints an analysis failure, or nil when there is none.
    var analysisFailure: String? {
        first { $0.severity == .error }.map { error in
            let location = error.path.map { " in \($0)" } ?? ""
            return TextTable.escapingControlCharacters("Analysis failed\(location): \(error.message)")
        }
    }
}

extension RevisionFlowDeltaReport {
    /// The first error an analysis reported, for the report or one of its files, as `analyze` prints it, or nil when
    /// the analysis succeeded.
    var analysisFailure: String? {
        diagnostics.analysisFailure ?? files.lazy.flatMap(\.diagnostics).analysisFailure
    }

    /// Writes the analysis failure, if any, to standard error and exits with status 1, as `analyze` does once its
    /// outputs are written.
    func exitIfAnalysisFailed(context: CommandContext) throws {
        try AnalysisFailure.exit(analysisFailure, context: context)
    }

    /// Runs a lookup in the report, such as finding a function by name, or other work that reads it. When that
    /// fails and the analysis failed too, writes the analysis failure to standard error before the lookup's error,
    /// since what the analysis could not read is missing from the report.
    func lookUp<Found>(context: CommandContext, _ lookup: () throws -> Found) throws -> Found {
        do {
            return try lookup()
        } catch {
            if let failure = analysisFailure {
                try? context.standardError.write(failure + "\n")
            }
            throw error
        }
    }
}

/// How a feature subcommand ends when an analysis behind its output failed.
enum AnalysisFailure {
    /// Writes `failure`, if any, to standard error and exits with status 1, as `analyze` does once its outputs are
    /// written. It comes before any status 2 that options such as `--exit-code` ask for.
    static func exit(_ failure: String?, context: CommandContext) throws {
        guard let failure else { return }
        try? context.standardError.write(failure + "\n")
        throw ExitCode(1)
    }
}
