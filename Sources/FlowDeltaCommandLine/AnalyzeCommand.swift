@preconcurrency import ArgumentParser
import FlowDeltaCore
import Foundation

/// `flowdelta analyze`: analyzes two revisions, or reads a saved report, and writes the report in one or more
/// formats.
struct AnalyzeCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Explain how two revisions change source control and data flow."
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

    /// Resolves the outputs before loading the report, so outputs that name one file fail before any analysis.
    func run(context: CommandContext) throws {
        let writer = try OutputWriter(context: context, destinations: output.plannedOutputs.map(\.destination))
        let report = try loadReport(context: context)
        try writer.write(output.render(report, appendices: features.appendices(for: report)))
    }

    /// The saved report `--report` names, or else a new analysis of the revisions.
    private func loadReport(context: CommandContext) throws -> RevisionFlowDeltaReport {
        if let report {
            return try ReportLoader(context: context).load(report)
        }
        let spec = try revisions.spec()
        let repositoryURL = repository.repositoryURL(in: context)
        let provider = context.makeRevisionProvider(context.environment)
        let analyzer = context.analyzer
        return try CommandRunner.wait {
            let comparison = try await provider.comparison(repositoryURL: repositoryURL, spec: spec)
            return try analyzer.analyze(comparison)
        }
    }
}
