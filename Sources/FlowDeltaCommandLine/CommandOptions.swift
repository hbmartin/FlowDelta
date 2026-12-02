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
    @Option(name: .long, help: "Output format: table, json, mermaid, or markdown.")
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

    var exportOptions: FlowDeltaExportOptions {
        FlowDeltaExportOptions(noise: noise, groupByConcern: groupByConcern, includeWalkthrough: walkthrough)
    }

    /// Every output in writing order: the primary format to `--output` or standard output, then each `--emit`.
    var plannedOutputs: [(format: CLIExportFormat, destination: OutputDestination)] {
        [(format, output.map { .file(path: $0) } ?? .standardOutput)]
            + emit.map { ($0.format, .file(path: $0.path)) }
    }

    /// Rejects two outputs to the same path, which would overwrite each other. Relative paths compare as this
    /// process's current directory resolves them.
    func validate() throws {
        var seen: Set<String> = []
        for case let .file(path) in plannedOutputs.map(\.destination) {
            let key = URL(fileURLWithPath: path).absoluteURL.standardizedFileURL.path
            guard seen.insert(key).inserted else {
                throw ValidationError("Two outputs write to \(path).")
            }
        }
    }

    /// Renders `report` and `appendices` once per format and pairs each rendering with its destinations.
    func render(
        _ report: RevisionFlowDeltaReport,
        appendices: [any FlowDeltaExportAppendix]
    ) throws -> [RenderedOutput] {
        var rendered: [CLIExportFormat: String] = [:]
        return try plannedOutputs.map { planned in
            if let text = rendered[planned.format] {
                return RenderedOutput(text: text, destination: planned.destination)
            }
            let text = try planned.format.render(report, options: exportOptions, appendices: appendices)
            rendered[planned.format] = text
            return RenderedOutput(text: text, destination: planned.destination)
        }
    }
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

/// An output format the command line accepts.
enum CLIExportFormat: String, CaseIterable, ExpressibleByArgument {
    case table
    case json
    case mermaid
    case markdown
}

extension FlowNoisePolicy: ExpressibleByArgument {
    /// Help shows the spelling `--noise` accepts rather than the Swift case name.
    public var defaultValueDescription: String {
        rawValue
    }
}
