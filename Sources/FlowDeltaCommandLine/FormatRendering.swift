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

    /// Renders `report` in this format.
    ///
    /// `appendices` are the feature appendices from ``AnalyzeFeatureOptions/appendices(for:)``. No feature produces
    /// one yet, so they are not rendered; they reach the exporter once its appendix overload exists.
    func render(
        _ report: RevisionFlowDeltaReport,
        options: FlowDeltaExportOptions,
        appendices _: [any Sendable]
    ) throws -> String {
        try FlowDeltaReportExporter().render(report, format: exportFormat, options: options)
    }
}
