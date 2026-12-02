import FlowDeltaCore
import FlowDeltaExport

extension CLIExportFormat {
    /// The library format this command line format renders.
    var exportFormat: FlowDeltaExportFormat {
        switch self {
        case .table: .table
        case .json: .json
        case .mermaid: .mermaid
        case .markdown: .markdown
        }
    }

    /// Renders `report` in this format, followed by `appendices` in the formats that carry them.
    func render(
        _ report: RevisionFlowDeltaReport,
        options: FlowDeltaExportOptions,
        appendices: [any FlowDeltaExportAppendix]
    ) throws -> String {
        try FlowDeltaReportExporter().render(report, format: exportFormat, options: options, appendices: appendices)
    }
}
