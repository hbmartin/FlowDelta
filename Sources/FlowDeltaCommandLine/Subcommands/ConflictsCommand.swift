@preconcurrency import ArgumentParser
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaExport

/// `flowdelta conflicts`: previews where two branches' changes, each made against a shared base, may interact.
struct ConflictsCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "conflicts",
        abstract: "Preview where two branches' changes may interact once merged.",
        discussion: """
        Both branches are analyzed against their merge base, or --base. Findings are review prompts that point at \
        code to read together; they never decide how a merge turns out. Exit status: 0 on success, 1 on an error \
        (including an analysis that failed, after the output is written), 2 with --exit-code when there are \
        findings (after the output is written), and 64 on a usage error.
        """
    )

    @OptionGroup var repository: RepositoryOptions

    @Option(
        name: .long,
        help: ArgumentHelp("Compare both branches with this commit instead of their merge base.", valueName: "revision")
    )
    var base: String?

    @Option(
        name: .long,
        help: ArgumentHelp("List at most this many findings (default: 50) and count the rest.", valueName: "count")
    )
    var maxFindings: Int?

    @Flag(name: .long, help: "Exit with status 2 when there are findings, listed or not, after writing the output.")
    var exitCode = false

    @OptionGroup var output: FeatureOutputOptions

    @Argument(help: "The left branch or commit.")
    var left: String

    @Argument(help: "The right branch or commit.")
    var right: String

    func validate() throws {
        if let maxFindings, maxFindings < 0 {
            throw ValidationError("--max-findings must be 0 or more.")
        }
        if left.isEmpty || right.isEmpty || base?.isEmpty == true {
            throw ValidationError("A revision cannot be empty.")
        }
    }

    func run(context: CommandContext) throws {
        let writer = try output.writer(context: context)
        let preview = try loadPreview(context: context)
        let text = switch output.resolvedFormat {
        case .text: ConflictPreviewRenderer().text(preview)
        case .markdown: ConflictPreviewRenderer().markdown(preview)
        case .json: try ConflictPreviewRenderer().json(preview)
        }
        let closed = try writer.write(text)
        try AnalysisFailure.exit((preview.diagnostics ?? []).analysisFailure, context: context)
        if exitCode, !preview.findings.isEmpty || preview.omittedCount > 0 {
            throw ExitCode(2)
        }
        if closed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// Loads and analyzes both branches against their base and previews where they interact.
    private func loadPreview(context: CommandContext) throws -> FlowConflictPreview {
        let provider = context.makeRevisionProvider(context.environment)
        let repositoryURL = repository.repositoryURL(in: context)
        let options = FlowConflictOptions(maxFindings: maxFindings ?? FlowConflictOptions().maxFindings)
        let branches = (left: left, right: right, base: base)
        return try CommandRunner.wait {
            try await FlowConflictAnalyzer().preview(
                left: branches.left,
                right: branches.right,
                base: branches.base,
                options: options
            ) { spec in
                try await provider.comparison(repositoryURL: repositoryURL, spec: spec)
            }
        }
    }
}
