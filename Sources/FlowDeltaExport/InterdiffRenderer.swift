import FlowDeltaCore
import Foundation

/// Renders an interdiff as plain text, Markdown or JSON.
///
/// Text and Markdown name both iterations' ranges, say when the base moved, and give a legend for the markers. Rows
/// follow grouped by file and numbered across files, in range-diff style: `1: = shippingTotal()`, or
/// `2: ! auditOrder() (2 nodes differ)` followed by one line per differing statement: `+` only in the new iteration,
/// `-` only in the previous one, and `~` changed between them. A count of the unlisted `=` rows and the interdiff's
/// diagnostics close the output.
public struct InterdiffRenderer: Sendable {
    /// The most terminal columns of a statement a line shows; longer statements end in "…".
    static let labelLimit = 60

    public init() {}

    /// Plain text with control characters escaped, ending in a newline.
    public func text(_ interdiff: FlowInterdiff) -> String {
        let style = Style.text
        var blocks = [header(interdiff, style: style)]
        var number = 0
        for (path, rows) in groups(interdiff) {
            var lines = [style.literal(path)]
            for row in rows {
                number += 1
                let detail = detail(row, style: style).map { " (\($0))" } ?? ""
                lines.append("  \(number): \(row.marker.symbol) \(style.literal(row.qualifiedName))\(detail)")
                lines += row.nodes.map { "       " + nodeLine($0, style: style) }
            }
            blocks.append(lines)
        }
        if let summary = summary(interdiff) {
            blocks.append([summary])
        }
        if !interdiff.diagnostics.isEmpty {
            blocks.append(["Notes:"] + interdiff.diagnostics.map {
                "  \($0.severity.rawValue): \(style.literal($0.message))"
            })
        }
        return blocks.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") + "\n"
    }

    /// A Markdown section headed `## Interdiff`, ending in a newline.
    public func markdown(_ interdiff: FlowInterdiff) -> String {
        let style = Style.markdown
        var blocks = header(interdiff, style: style).map { [$0] }
        var number = 0
        for (path, rows) in groups(interdiff) {
            var lines = ["### \(style.literal(path))", ""]
            for row in rows {
                number += 1
                let detail = detail(row, style: style).map { " — \($0)" } ?? ""
                lines.append(
                    "- **\(number)** \(style.symbol(row.marker.symbol)) \(style.literal(row.qualifiedName))\(detail)"
                )
                lines += row.nodes.map { "  - " + nodeLine($0, style: style) }
            }
            blocks.append(lines)
        }
        if let summary = summary(interdiff) {
            blocks.append([summary])
        }
        if !interdiff.diagnostics.isEmpty {
            let notes = interdiff.diagnostics.map {
                "> **Interdiff \($0.severity.rawValue):** \(Self.markdownEscaped($0.message))"
            }
            blocks.append(Array(notes.map { [">", $0] }.joined().dropFirst()))
        }
        return blocks.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") + "\n"
    }

    /// Pretty-printed JSON with sorted keys, ending in a newline.
    public func json(_ interdiff: FlowInterdiff) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let rendered = try String(data: encoder.encode(interdiff), encoding: .utf8) else {
            throw FlowDeltaExportError.stringEncoding
        }
        return rendered + "\n"
    }

    // MARK: Parts

    /// How names, statements and markers are written.
    private enum Style {
        case text
        case markdown

        /// A name, path, revision or message: escaped in text, a code span in Markdown.
        func literal(_ text: String) -> String {
            switch self {
            case .text: TextTable.escapingControlCharacters(text)
            case .markdown: FlowWalkthrough.code(TextTable.escapingControlCharacters(text))
            }
        }

        /// A statement, as a code span in either style: on one line, with control characters escaped, then cut to
        /// `labelLimit` columns, so the escapes count toward the limit.
        func statement(_ text: String?) -> String {
            let line = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let escaped = TextTable.escapingControlCharacters(line)
            return FlowWalkthrough.code(DisplayWidth.truncate(escaped, toWidth: InterdiffRenderer.labelLimit))
        }

        /// A marker symbol: bare in text, a code span in Markdown.
        func symbol(_ symbol: String) -> String {
            self == .text ? symbol : "`\(symbol)`"
        }

        var rebasedNote: String {
            self == .text ? "(rebased)" : "*(rebased)*"
        }
    }

    /// The title, the rebase line when the base moved, and the legend.
    private func header(_ interdiff: FlowInterdiff, style: Style) -> [String] {
        let previous = interdiff.previous
        let current = interdiff.current
        let ranges = style.literal("\(previous.base.value)..\(previous.target.value)") + " → "
            + style.literal("\(current.base.value)..\(current.target.value)")
        var lines = [style == .text ? "Interdiff: \(ranges)" : "## Interdiff \(ranges)"]
        if interdiff.isRebased {
            let marked = style == .text ? "(rebased)" : "*rebased*"
            lines.append(
                "Rebased from \(style.literal(previous.base.value)) onto \(style.literal(current.base.value)): "
                    + "differences that come only from the new base are marked \(marked)."
            )
        }
        lines.append(FlowInterdiffMarker.allCases.map { "\(style.symbol($0.symbol)) \(meaning(of: $0))" }
            .joined(separator: " · "))
        return lines
    }

    private func meaning(of marker: FlowInterdiffMarker) -> String {
        switch marker {
        case .same: "same change"
        case .differs: "different change"
        case .dropped: "only in the previous iteration"
        case .introduced: "only in the new iteration"
        }
    }

    /// The rows grouped by path, in row order. A path is its bytes, so the files at two spellings of a path, with an
    /// accent composed two ways, get a group each.
    private func groups(_ interdiff: FlowInterdiff) -> [(path: String, rows: [FlowInterdiffRow])] {
        var groups: [(path: String, rows: [FlowInterdiffRow])] = []
        for row in interdiff.rows {
            if let last = groups.last, ExactPath.isSame(last.path, as: row.path) {
                groups[groups.count - 1].rows.append(row)
            } else {
                groups.append((row.path, [row]))
            }
        }
        return groups
    }

    private func summary(_ interdiff: FlowInterdiff) -> String? {
        if interdiff.rows.isEmpty, interdiff.unchangedCount == 0 {
            return "Neither iteration changes a function."
        }
        let omitted = interdiff.omittedUnchangedCount
        guard omitted > 0 else { return nil }
        return omitted == 1
            ? "1 function has the same change in both iterations and is not listed."
            : "\(omitted) functions have the same change in both iterations and are not listed."
    }

    /// What sets a row apart, or nil for a `=` row.
    private func detail(_ row: FlowInterdiffRow, style: Style) -> String? {
        switch row.marker {
        case .same:
            return nil
        case .dropped:
            return "\(row.previous?.kind.rawValue ?? "changed") only in the previous iteration"
        case .introduced:
            return "\(row.current?.kind.rawValue ?? "changed") only in the new iteration"
        case .differs:
            var parts: [String] = []
            if let previous = row.previous?.kind, let current = row.current?.kind, previous != current {
                parts.append("was \(previous.rawValue), now \(current.rawValue)")
            }
            parts += row.reasons.compactMap { reason(reason: $0, row: row, style: style) }
            return parts.isEmpty ? nil : parts.joined(separator: "; ")
        }
    }

    /// The phrase for one reason; a moved base goes unsaid when rebased statements already say it.
    private func reason(reason: FlowInterdiffReason, row: FlowInterdiffRow, style: Style) -> String? {
        switch reason {
        case .statements: statements(row)
        case .controlFlow: "control flow differs"
        case .body: "bodies differ, compared whole bodies"
        case .declaration: "declaration differs"
        case .location: row.previous.map { "file differs, was \(style.literal($0.path))" } ?? "file differs"
        case .baseMoved: row.rebasedNodeCount == 0 ? "base moved" : nil
        }
    }

    private func statements(_ row: FlowInterdiffRow) -> String {
        let count = row.differingNodeCount
        var text = count == 1 ? "1 node differs" : "\(count) nodes differ"
        if row.nodes.count < count {
            text += ", \(row.nodes.count) listed"
        }
        let rebased = row.rebasedNodeCount
        if rebased > 0 {
            text += rebased == count ? ", all from the base move" : ", \(rebased) from the base move"
        }
        return text
    }

    private func nodeLine(_ node: FlowInterdiffNode, style: Style) -> String {
        let line = switch node.change {
        case .added:
            "\(style.symbol("+")) \(style.statement(node.currentLabel))"
        case .removed:
            "\(style.symbol("-")) \(style.statement(node.previousLabel))"
        case .modified:
            "\(style.symbol("~")) \(style.statement(node.previousLabel)) → \(style.statement(node.currentLabel))"
        }
        return node.rebased ? "\(line) \(style.rebasedNote)" : line
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]

    /// `text` on one line, with control characters and Markdown's inline punctuation escaped.
    private static func markdownEscaped(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        var result = ""
        for character in TextTable.escapingControlCharacters(line) {
            if markdownPunctuation.contains(character) {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }
}
