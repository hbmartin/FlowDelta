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
        Color table output: auto (only on a terminal standard output, unless NO_COLOR is set or TERM is dumb), \
        always, or never.
        """
    )
    var color: ColorMode = .auto

    @Option(
        name: .long,
        help: ArgumentHelp(
            """
            Fit table lines to this many columns; 0 for no limit. Default for standard output: the terminal's width, \
            then COLUMNS.
            """,
            valueName: "columns"
        )
    )
    var width: Int?

    @OptionGroup var formats: FormatOptions

    func validate() throws {
        if let width, width < 0 {
            throw ValidationError("--width must be 0 (no limit) or more.")
        }
    }

    /// The export options every output starts from: the noise, grouping, walkthrough, unchanged entities and
    /// `--width`. Each output's style and default width come from ``exportOptions(for:to:terminal:)``.
    var exportOptions: FlowDeltaExportOptions {
        FlowDeltaExportOptions(
            noise: noise,
            groupByConcern: groupByConcern,
            includeWalkthrough: walkthrough,
            listsUnchangedEntities: showUnchanged,
            maximumWidth: width
        )
    }

    /// The export options of a `format` output to `destination`. A table gets the `--color` style, and its width
    /// is `--width` or, on standard output, the terminal's. Other formats ignore both, so they get neither.
    func exportOptions(
        for format: CLIExportFormat,
        to destination: OutputDestination,
        terminal: Terminal
    ) -> FlowDeltaExportOptions {
        var options = exportOptions
        guard format == .table else {
            options.maximumWidth = nil
            return options
        }
        let toStandardOutput = destination == .standardOutput
        options.style = color.style(toStandardOutput: toStandardOutput, terminal: terminal)
        if width == nil, toStandardOutput {
            options.maximumWidth = terminal.standardOutputWidth
        }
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

    /// Renders `report` and `appendices` once per format and options, and pairs each rendering with its
    /// destinations. `terminal` decides the tables' style and width; `paths` gives the range formats the
    /// repository's root and every changed path.
    func render(
        _ report: RevisionFlowDeltaReport,
        appendices: [any FlowDeltaExportAppendix],
        terminal: Terminal = .none,
        paths: RevisionPaths = RevisionPaths()
    ) throws -> [RenderedOutput] {
        let settings = formats.settings(paths)
        var rendered: [RenderKey: String] = [:]
        return try plannedOutputs.map { planned in
            let options = exportOptions(for: planned.format, to: planned.destination, terminal: terminal)
            let key = RenderKey(format: planned.format, options: options)
            if let text = rendered[key] {
                return RenderedOutput(text: text, destination: planned.destination)
            }
            let text = try planned.format.render(report, options: options, settings: settings, appendices: appendices)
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

extension FlowNoisePolicy: ExpressibleByArgument {
    /// Help shows the spelling `--noise` accepts rather than the Swift case name.
    public var defaultValueDescription: String {
        rawValue
    }
}
