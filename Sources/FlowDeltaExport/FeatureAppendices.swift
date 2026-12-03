import FlowDeltaCore

/// A path delta report as an export appendix: `appendices.paths` in JSON, holding the report's own encoding, and a
/// "Paths" section in table and Markdown output, written as `PathDeltaRenderer` writes the report.
///
/// Read it back with `document.appendices?["paths"]?.decode(FlowPathDeltaReport.self)`.
public struct PathDeltaAppendix: FlowDeltaExportAppendix, Hashable {
    public let report: FlowPathDeltaReport

    public init(_ report: FlowPathDeltaReport) {
        self.report = report
    }

    public var key: String {
        "paths"
    }

    public var title: String {
        "Paths"
    }

    public func json() throws -> FlowDeltaJSONValue {
        try FlowDeltaJSONValue(encoding: report)
    }

    public func text() -> String {
        PathDeltaRenderer().text(report)
    }

    /// The renderer's Markdown below the section's own heading.
    public func markdown() -> String {
        FeatureAppendixMarkdown.body(of: PathDeltaRenderer().markdown(report))
    }
}

/// A coverage report as an export appendix: `appendices.coverage` in JSON, holding the report's own encoding, and a
/// "Coverage" section of untested changes in table and Markdown output, written as `CoverageGapRenderer` writes it.
///
/// Read it back with `document.appendices?["coverage"]?.decode(FlowCoverageReport.self)`.
public struct CoverageAppendix: FlowDeltaExportAppendix, Hashable {
    public let report: FlowCoverageReport

    public init(_ report: FlowCoverageReport) {
        self.report = report
    }

    public var key: String {
        "coverage"
    }

    public var title: String {
        "Coverage"
    }

    public func json() throws -> FlowDeltaJSONValue {
        try FlowDeltaJSONValue(encoding: report)
    }

    public func text() -> String {
        CoverageGapRenderer().text(report)
    }

    /// The renderer's Markdown below the section's own heading.
    public func markdown() -> String {
        FeatureAppendixMarkdown.body(of: CoverageGapRenderer().markdown(report))
    }
}

enum FeatureAppendixMarkdown {
    /// A renderer's Markdown section without its `## ` heading and the blank lines after it, since the export writes
    /// the appendix's own heading.
    static func body(of section: String) -> String {
        guard section.hasPrefix("## ") else { return section }
        var lines = section.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
        while lines.first?.isEmpty == true {
            lines = lines.dropFirst()
        }
        return lines.joined(separator: "\n")
    }
}
