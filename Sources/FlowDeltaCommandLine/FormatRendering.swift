@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// An output format the command line accepts: the library's formats (`FlowDeltaExportFormat`) and the interop
/// formats with exporters of their own.
enum CLIExportFormat: String, CaseIterable, ExpressibleByArgument {
    case table
    case json
    case mermaid
    case markdown
    /// A SARIF 2.1.0 log for code scanning (`SARIFExporter`).
    case sarif
    /// The target lines the revision changed or affected, as JSON (`AffectedRanges`).
    case ranges
    /// The ranges as a CodeQL data extension for diff-informed queries (`CodeQLExtensionExporter`).
    case codeqlRanges = "codeql-ranges"
    /// A GitHub pull request comment (`PullRequestCommentExporter`).
    case prComment = "pr-comment"

    /// Help shows the spelling `--format` accepts rather than the Swift case name.
    var defaultValueDescription: String {
        rawValue
    }

    /// The library format this command line format renders, or nil for a format with its own exporter.
    var exportFormat: FlowDeltaExportFormat? {
        switch self {
        case .table: .table
        case .json: .json
        case .mermaid: .mermaid
        case .markdown: .markdown
        case .sarif, .ranges, .codeqlRanges, .prComment: nil
        }
    }

    /// Whether the format lists the revision's affected line ranges.
    var listsRanges: Bool {
        self == .ranges || self == .codeqlRanges
    }

    /// Renders `report` in this format, followed by `appendices` in the formats that carry them.
    func render(
        _ report: RevisionFlowDeltaReport,
        options: FlowDeltaExportOptions,
        settings: FormatSettings = FormatSettings(),
        appendices: [any FlowDeltaExportAppendix]
    ) throws -> String {
        let exporter = FlowDeltaReportExporter()
        switch self {
        case .table, .json, .markdown:
            return try exporter.render(report, format: exportFormat ?? .table, options: options, appendices: appendices)
        case .mermaid:
            guard settings.mermaidScope == .changed else {
                return try exporter.render(report, format: .mermaid, options: options, appendices: appendices)
            }
            return settings.mermaid.render(report, options: options)
        case .sarif:
            return try SARIFExporter(toolVersion: FlowDeltaVersion.current).render(report, options: options)
        case .ranges:
            return try AffectedRanges(
                report: report,
                scope: settings.rangeScope,
                noise: options.noise,
                additionalChangedPaths: settings.changedPaths
            ).json()
        case .codeqlRanges:
            guard let sourceRoot = settings.sourceRoot else {
                throw ValidationError(
                    "codeql-ranges needs --ranges-root, the directory CodeQL's database was made from."
                )
            }
            return try CodeQLExtensionExporter(sourceRoot: sourceRoot).render(
                report,
                scope: settings.rangeScope,
                noise: options.noise,
                additionalChangedPaths: settings.changedPaths
            )
        case .prComment:
            return PullRequestCommentExporter(mermaid: settings.mermaid).render(report, options: options)
        }
    }
}

/// What the formats need besides the report and its export options.
struct FormatSettings {
    var mermaidScope: MermaidScope = .full
    /// How changed-scope and pull request comment diagrams are drawn.
    var mermaid = ScopedMermaid()
    var rangeScope: AffectedRangeScope = .impact
    /// The absolute directory `codeql-ranges` joins paths to, or nil when it is unknown.
    var sourceRoot: String?
    /// Target paths the revision added, modified or renamed to, whatever their language, for the range formats.
    var changedPaths: [String] = []
}

/// Which nodes a Mermaid diagram draws.
enum MermaidScope: String, CaseIterable, ExpressibleByArgument {
    /// Every node of every changed function.
    case full
    /// Changed and affected nodes with some context, folding the rest (`ScopedMermaid`).
    case changed
}

extension AffectedRangeScope: ExpressibleByArgument {
    /// Help shows the spelling `--range-scope` accepts rather than the Swift case name.
    public var defaultValueDescription: String {
        rawValue
    }
}

/// Options of the Mermaid and range formats.
struct FormatOptions: ParsableArguments {
    @Option(
        name: .long,
        help: """
        Mermaid diagram scope: full draws every node; changed draws changed and affected nodes, with context, and \
        folds the rest.
        """
    )
    var mermaidScope: MermaidScope = .full

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Draw unchanged nodes this many edges from a change, in changed-scope and pr-comment diagrams.",
            valueName: "hops"
        )
    )
    var mermaidContext = 1

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Cut node labels to this many columns in changed-scope and pr-comment diagrams.",
            valueName: "columns"
        )
    )
    var mermaidLabelLimit = 40

    @Option(
        name: .long,
        help: """
        Lines the ranges and codeql-ranges formats list: changed, impact (changed and affected), or functions \
        (whole changed functions).
        """
    )
    var rangeScope: AffectedRangeScope = .impact

    @Option(
        name: .long,
        help: ArgumentHelp(
            """
            The directory codeql-ranges joins paths to: the repository's top level as checked out where CodeQL \
            runs (default: this repository's top level). Paths are relative to the top level, so in a monorepo \
            pass the top level even when CodeQL analyzes a subdirectory.
            """,
            valueName: "directory"
        )
    )
    var rangesRoot: String?

    func validate() throws {
        guard mermaidContext >= 0 else {
            throw ValidationError("--mermaid-context must be 0 or more.")
        }
        guard mermaidLabelLimit >= 1 else {
            throw ValidationError("--mermaid-label-limit must be at least 1.")
        }
        guard rangesRoot?.isEmpty != true else {
            throw ValidationError("--ranges-root cannot be empty.")
        }
    }

    /// The format settings for these options, with `paths` from the repository.
    func settings(_ paths: RevisionPaths) -> FormatSettings {
        FormatSettings(
            mermaidScope: mermaidScope,
            mermaid: ScopedMermaid(contextHops: mermaidContext, labelLimit: mermaidLabelLimit),
            rangeScope: rangeScope,
            sourceRoot: paths.sourceRoot,
            changedPaths: paths.changedPaths
        )
    }
}
