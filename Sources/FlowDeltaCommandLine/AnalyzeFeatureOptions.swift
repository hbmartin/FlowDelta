@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// Options of `analyze` that append feature documents to its output: `--paths`, and test coverage with `--coverage`.
/// Table and Markdown outputs end with a section per document, and JSON holds them under `appendices`; other formats
/// leave them out. Without these options, every output is exactly as before.
struct AnalyzeFeatureOptions: ParsableArguments {
    @Flag(
        name: .long,
        help: "Append the execution paths each changed function adds, removes or changes (table, json and markdown)."
    )
    var paths = false

    @OptionGroup var coverage: CoverageOptions

    /// The appendices the options ask for, computed from the analyzed report as `noise` shows it, in the order
    /// outputs list them: paths, then coverage. Coverage files resolve in `context`'s current directory.
    func appendices(
        for report: RevisionFlowDeltaReport,
        noise: FlowNoisePolicy,
        context: CommandContext
    ) throws -> [any FlowDeltaExportAppendix] {
        var appendices: [any FlowDeltaExportAppendix] = []
        if paths {
            try appendices.append(PathDeltaAppendix(PathsCommand.paths(of: report, noise: noise)))
        }
        if let coverage = try coverage.coverage(for: report, noise: noise, context: context) {
            appendices.append(CoverageAppendix(coverage.report))
        }
        return appendices
    }
}
