import FlowDeltaCore

/// A section a feature adds to an export, such as a path, coverage or conflict document.
///
/// ``FlowDeltaReportExporter/render(_:format:options:appendices:)`` writes each appendix after the report: JSON
/// under `appendices.<key>` (see ``FlowDeltaJSONDocument/appendices``), table output as `text()` below the
/// underlined title, and Markdown as `markdown()` below a `##` heading. Mermaid output has no place for an appendix
/// and leaves it out.
///
/// A `Codable` document conforms by adding `key`, `title`, `text()` and `markdown()`; its `json()` is then its own
/// encoding, and a reader gets it back with `document.appendices?[key]?.decode(Document.self)`.
public protocol FlowDeltaExportAppendix: Sendable {
    /// The appendix's name under `appendices` in JSON, such as `paths` or `coverage`. It must not be empty, and no
    /// two appendices of one export may share it.
    var key: String { get }
    /// The heading table and Markdown output write above the appendix. Line breaks in it are written as spaces.
    var title: String { get }
    /// The appendix as JSON.
    func json() throws -> FlowDeltaJSONValue
    /// The appendix as plain text for table output. Every line break (`\n`, `\r\n`, `\r`, U+2028 and the rest) ends a
    /// line, blank lines are kept, other control characters are written as visible escapes as the table's are, and
    /// trailing line breaks are dropped.
    func text() -> String
    /// The appendix as Markdown, below its heading. Trailing line breaks are dropped.
    func markdown() -> String
}

public extension FlowDeltaExportAppendix where Self: Encodable {
    /// The appendix's own encoding.
    func json() throws -> FlowDeltaJSONValue {
        try FlowDeltaJSONValue(encoding: self)
    }
}

/// Why an export cannot write its appendices.
public enum FlowDeltaExportAppendixError: Error, Equatable, Sendable {
    /// An appendix's key is empty.
    case emptyKey
    /// Two or more appendices have this key.
    case duplicateKey(String)
}

public extension FlowDeltaReportExporter {
    /// The report in `format` followed by `appendices` in the order given; JSON writes them by key instead. Without
    /// appendices the output is exactly ``render(_:format:options:)``'s. Throws ``FlowDeltaExportAppendixError``
    /// for an empty or repeated key in any format, Mermaid included.
    func render(
        _ report: RevisionFlowDeltaReport,
        format: FlowDeltaExportFormat,
        options: FlowDeltaExportOptions,
        appendices: [any FlowDeltaExportAppendix]
    ) throws -> String {
        try Self.validateKeys(of: appendices)
        switch format {
        case .json where !appendices.isEmpty:
            let context = ExportContext(report: report, options: options)
            var values: [String: FlowDeltaJSONValue] = [:]
            for appendix in appendices {
                values[appendix.key] = try appendix.json()
            }
            return try encode(FlowDeltaJSONDocument(
                report: context.report,
                walkthrough: context.walkthrough,
                appendices: values
            ))
        case .table:
            return try render(report, format: format, options: options) + appendices.map(Self.textSection).joined()
        case .markdown:
            return try render(report, format: format, options: options)
                + appendices.map(Self.markdownSection).joined()
        case .json, .mermaid:
            return try render(report, format: format, options: options)
        }
    }

    private static func validateKeys(of appendices: [any FlowDeltaExportAppendix]) throws {
        var seen: Set<String> = []
        for appendix in appendices {
            guard !appendix.key.isEmpty else { throw FlowDeltaExportAppendixError.emptyKey }
            guard seen.insert(appendix.key).inserted else {
                throw FlowDeltaExportAppendixError.duplicateKey(appendix.key)
            }
        }
    }

    /// A blank line, the escaped title underlined with dashes, then the escaped text one line at a time.
    private static func textSection(_ appendix: any FlowDeltaExportAppendix) -> String {
        let title = TextTable.escapingControlCharacters(oneLine(appendix.title))
        let body = withoutTrailingLineBreaks(appendix.text())
        let lines = body.isEmpty ? [] : body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let underline = String(repeating: "-", count: max(DisplayWidth.columns(of: title), 1))
        return (["", title, underline] + lines.map { TextTable.escapingControlCharacters(String($0)) })
            .joined(separator: "\n") + "\n"
    }

    /// A blank line, a `##` heading, then the Markdown after a blank line.
    private static func markdownSection(_ appendix: any FlowDeltaExportAppendix) -> String {
        let body = withoutTrailingLineBreaks(appendix.markdown())
        return "\n## \(oneLine(appendix.title))\n" + (body.isEmpty ? "" : "\n\(body)\n")
    }

    private static func oneLine(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    private static func withoutTrailingLineBreaks(_ text: String) -> String {
        var text = Substring(text)
        while text.last?.isNewline == true {
            text = text.dropLast()
        }
        return String(text)
    }
}
