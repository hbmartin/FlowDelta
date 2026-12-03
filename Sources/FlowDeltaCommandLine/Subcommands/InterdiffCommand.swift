@preconcurrency import ArgumentParser
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaExport

/// `flowdelta interdiff`: compares two iterations of a branch, such as before and after a force-push, function by
/// function.
struct InterdiffCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "interdiff",
        abstract: "Compare two iterations of a change, such as before and after a force-push.",
        discussion: """
        Give the previous and the new iteration as ranges (flowdelta interdiff main..topic@{1} main..topic), or \
        as reports saved with flowdelta --format json (--from-report and --to-report). Rows follow range-diff: \
        = both iterations change the function alike, ! differently, < only the previous one, > only the new one. \
        Saved reports are compared without Git, so a function a rebase renamed or moved is followed only within \
        files whose base both reports have. Exit status: 0 on success, 1 on an error (including an analysis that \
        failed, after the output is written), and 64 on a usage error.
        """
    )

    @OptionGroup var repository: RepositoryOptions

    @Option(
        name: .customLong("from-report"),
        help: ArgumentHelp("The previous iteration's report, saved with --format json.", valueName: "file.json")
    )
    var fromReport: String?

    @Option(
        name: .customLong("to-report"),
        help: ArgumentHelp("The new iteration's report, saved with --format json.", valueName: "file.json")
    )
    var toReport: String?

    @Flag(name: .long, help: "Also list the functions both iterations change alike (=).")
    var all = false

    @OptionGroup var analysis: AnalysisOptions

    @OptionGroup var output: FeatureOutputOptions

    @Argument(help: ArgumentHelp("The previous and the new iteration, each a range A..B or A...B.", valueName: "range"))
    var ranges: [String] = []

    func validate() throws {
        if fromReport != nil || toReport != nil {
            guard fromReport != nil, toReport != nil else {
                throw ValidationError("--from-report and --to-report name both iterations' reports, so give both.")
            }
            guard ranges.isEmpty else {
                throw ValidationError("--from-report and --to-report compare saved reports, so they take no ranges.")
            }
        } else {
            _ = try specs()
        }
    }

    /// The previous and the new iteration that the ranges name.
    func specs() throws -> (previous: RevisionSpec, current: RevisionSpec) {
        guard ranges.count == 2 else {
            throw ValidationError(
                "Give two ranges, the previous iteration's and the new one's, such as main..topic@{1} main..topic, "
                    + "or --from-report and --to-report."
            )
        }
        let parsed = try ranges.map { range in
            guard let spec = RevisionSpec.parseRange(range) else {
                throw ValidationError("\(range) is not a revision range. Give each iteration as A..B or A...B.")
            }
            return spec
        }
        return (parsed[0], parsed[1])
    }

    func run(context: CommandContext) throws {
        let writer = try output.writer(context: context)
        let interdiff = try compare(context: context)
        let text = switch output.resolvedFormat {
        case .text: InterdiffRenderer().text(interdiff)
        case .markdown: InterdiffRenderer().markdown(interdiff)
        case .json: try InterdiffRenderer().json(interdiff)
        }
        let closed = try writer.write(text)
        try AnalysisFailure.exit(interdiff.diagnostics.analysisFailure, context: context)
        if closed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// Compares the saved reports, or else analyzes both ranges and compares them.
    private func compare(context: CommandContext) throws -> FlowInterdiff {
        let options = FlowInterdiffOptions(includeUnchanged: all)
        let maximumConcurrency = analysis.maximumConcurrency
        if let fromReport, let toReport {
            let loader = ReportLoader(context: context)
            let previous = try loader.load(fromReport)
            let current = try loader.load(toReport)
            return try CommandRunner.wait {
                try await FlowInterdiffAnalyzer().interdiff(
                    previous: previous,
                    current: current,
                    options: options,
                    maximumConcurrency: maximumConcurrency
                )
            }
        }
        let iterations = try specs()
        let provider = context.makeRevisionProvider(context.environment)
        let repositoryURL = repository.repositoryURL(in: context)
        return try CommandRunner.wait {
            try await FlowInterdiffAnalyzer().interdiff(
                previous: iterations.previous,
                current: iterations.current,
                options: options,
                maximumConcurrency: maximumConcurrency
            ) { spec in
                try await provider.comparison(repositoryURL: repositoryURL, spec: spec)
            }
        }
    }
}
