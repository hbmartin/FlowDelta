@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// The repository a command reads.
struct RepositoryOptions: ParsableArguments {
    @Option(name: [.customShort("C"), .long], help: "Path to the Git repository.")
    var repository = "."

    /// The repository's directory, resolving a relative path in `context`'s current directory.
    func repositoryURL(in context: CommandContext) -> URL {
        context.fileURL(repository, isDirectory: true)
    }
}

/// What a command writes and how: the primary format and destination, extra `--emit` outputs, and the export options
/// every output shares.
struct OutputOptions: ParsableArguments {
    @Option(
        name: .long,
        help: "Output format: table, json, mermaid, markdown, sarif, ranges, codeql-ranges, or pr-comment."
    )
    var format: CLIExportFormat = .table

    @Option(name: [.customShort("o"), .long], help: "Write output to this path instead of standard output.")
    var output: String?

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Also write another format to a file from the same analysis. Repeatable.",
            valueName: "format=path"
        )
    )
    var emit: [EmitTarget] = []

    @Option(name: .long, help: "Noise to hide: show-all, hide-formatting, or hide-cosmetic. Rewrites are never hidden.")
    var noise: FlowNoisePolicy = .showAll

    @Flag(name: .long, help: "Group the triage by concern and note a tangled revision.")
    var groupByConcern = false

    @Flag(name: .long, help: "Append walkthrough steps (table, json, and markdown).")
    var walkthrough = false

    @Flag(name: .long, help: "List unchanged entities in the table and markdown triage.")
    var showUnchanged = false

    @Option(
        name: .long,
        help: """
        Color the table of standard output or --output: auto (only on a terminal, unless NO_COLOR is set or TERM \
        is dumb), always, or never. --emit files are never colored.
        """
    )
    var color: ColorMode = .auto

    @Option(
        name: .long,
        help: ArgumentHelp(
            """
            Fit the table of standard output or --output to this many columns; 0 for no limit. Default on a \
            terminal: its width, then COLUMNS. --emit files are never cut.
            """,
            valueName: "columns"
        )
    )
    var width: Int?

    @Option(
        name: .long,
        help: """
        JSON detail: full (every node, edge, graph and source) or summary (changed nodes and edges, counts, \
        concerns and causality only; far smaller). Applies to every json output.
        """
    )
    var jsonDetail: FlowDeltaJSONDetail = .full

    @OptionGroup var formats: FormatOptions

    func validate() throws {
        if let width, width < 0 {
            throw ValidationError("--width must be 0 (no limit) or more.")
        }
    }

    /// The export options every output starts from: the noise, grouping, walkthrough, unchanged entities and
    /// `--width`. Each output's style and width come from ``exportOptions(for:isPrimary:terminal:)``.
    var exportOptions: FlowDeltaExportOptions {
        FlowDeltaExportOptions(
            noise: noise,
            groupByConcern: groupByConcern,
            includeWalkthrough: walkthrough,
            listsUnchangedEntities: showUnchanged,
            maximumWidth: width
        )
    }

    /// The export options of a `format` output. Only a table that is the primary output, to `--output` or standard
    /// output, gets the `--color` style and a width: `--width`, or on standard output the terminal's. `--emit` files
    /// are plain and whole, and other formats ignore style and width, so they get neither.
    func exportOptions(
        for format: CLIExportFormat,
        isPrimary: Bool,
        terminal: Terminal
    ) -> FlowDeltaExportOptions {
        var options = exportOptions
        options.maximumWidth = nil
        guard format == .table, isPrimary else { return options }
        let toStandardOutput = output == nil
        options.style = color.style(toStandardOutput: toStandardOutput, terminal: terminal)
        options.maximumWidth = width ?? (toStandardOutput ? terminal.standardOutputWidth : nil)
        return options
    }

    /// Every output in writing order: the primary format to `--output` or standard output, then each `--emit`.
    var plannedOutputs: [(format: CLIExportFormat, destination: OutputDestination)] {
        [(format, output.map { .file(path: $0) } ?? .standardOutput)]
            + emit.map { ($0.format, .file(path: $0.path)) }
    }

    /// Whether any output is written in `format`.
    func writes(_ format: CLIExportFormat) -> Bool {
        plannedOutputs.contains { $0.format == format }
    }

    /// Whether every output comes out of a saved summary (`--json-detail summary`) as it would from the full
    /// report: only table output, under the noise the summary was saved with (`--noise show-all`) and without
    /// `--walkthrough`. `--fail-on` gates a summary as it gates the full report.
    var rendersFromSummary: Bool {
        noise == .showAll && !walkthrough && plannedOutputs.allSatisfy { $0.format == .table }
    }

    /// Renders `report` and `appendices` once per format and options, and pairs each rendering with its
    /// destinations. `terminal` decides the tables' style and width; `paths` gives the range formats the
    /// repository's root and every changed path. JSON is a summary under `--json-detail summary`.
    func render(
        _ report: RevisionFlowDeltaReport,
        appendices: [any FlowDeltaExportAppendix],
        terminal: Terminal = .none,
        paths: RevisionPaths = RevisionPaths()
    ) throws -> [RenderedOutput] {
        let settings = formats.settings(paths)
        var rendered: [RenderKey: String] = [:]
        return try plannedOutputs.enumerated().map { index, planned in
            let options = exportOptions(for: planned.format, isPrimary: index == 0, terminal: terminal)
            let key = RenderKey(format: planned.format, options: options)
            if let text = rendered[key] {
                return RenderedOutput(text: text, destination: planned.destination)
            }
            let text = try planned.format == .json && jsonDetail == .summary
                ? FlowDeltaReportExporter().jsonSummary(report, options: options, appendices: appendices)
                : planned.format.render(report, options: options, settings: settings, appendices: appendices)
            rendered[key] = text
            return RenderedOutput(text: text, destination: planned.destination)
        }
    }
}

/// A format and the options it renders with, which outputs that render alike share.
private struct RenderKey: Hashable {
    let format: CLIExportFormat
    let options: FlowDeltaExportOptions
}

/// One `--emit format=path` output.
struct EmitTarget: ExpressibleByArgument, Hashable {
    let format: CLIExportFormat
    let path: String

    init?(argument: String) {
        guard let separator = argument.firstIndex(of: "="),
              let format = CLIExportFormat(rawValue: String(argument[..<separator]))
        else { return nil }
        let path = String(argument[argument.index(after: separator)...])
        guard !path.isEmpty else { return nil }
        self.format = format
        self.path = path
    }
}

extension FlowDeltaJSONDetail: ExpressibleByArgument {
    /// Help shows the spelling `--json-detail` accepts rather than the Swift case name.
    public var defaultValueDescription: String {
        rawValue
    }
}

extension FlowNoisePolicy: ExpressibleByArgument {
    /// Help shows the spelling `--noise` accepts rather than the Swift case name.
    public var defaultValueDescription: String {
        rawValue
    }
}
