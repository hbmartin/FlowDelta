import FlowDeltaCore

/// Renders a coverage report's untested changes as a section to follow a table or Markdown export: a summary line,
/// the untested changes grouped by function with a 1-based `path:line`, how many changes have unknown coverage,
/// and the coverage diagnostics.
public struct CoverageGapRenderer: Sendable {
    /// The most terminal columns of a node label a line shows; longer labels end in "…".
    static let labelLimit = 60

    public init() {}

    /// Plain text, ending in a newline.
    public func text(_ report: FlowCoverageReport) -> String {
        var lines = [summary(report)]
        for group in groups(report) {
            lines.append("• \(group.name)")
            lines += group.changes.map { change in
                "  \(location(change))  \(label(change.node.label))  [\(outcome(change.node))]"
            }
        }
        lines += notes(report)
        lines += report.diagnostics.map { "Coverage \($0.severity.rawValue): \($0.message)" }
        return lines.map(TextTable.escapingControlCharacters).joined(separator: "\n") + "\n"
    }

    /// A Markdown section headed `## Untested changes`, ending in a newline.
    public func markdown(_ report: FlowCoverageReport) -> String {
        var lines = ["## Untested changes", "", summary(report) + "."]
        for group in groups(report) {
            lines += ["", "### \(code(group.name))", ""]
            lines += group.changes.map { change in
                "- \(code(location(change))) \(code(label(change.node.label))) — \(outcome(change.node))"
            }
        }
        let notes = notes(report)
        if !notes.isEmpty {
            lines += [""] + notes
        }
        for (index, diagnostic) in report.diagnostics.enumerated() {
            lines += (index == 0 ? [""] : [">"]) +
                ["> **Coverage \(diagnostic.severity.rawValue):** \(escaped(diagnostic.message))"]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Parts

    private struct Group {
        let name: String
        var changes: [UntestedChange]
    }

    /// The untested changes grouped by function, in the order each function's first untested change appears.
    private func groups(_ report: FlowCoverageReport) -> [Group] {
        var groups: [Group] = []
        var indexByFunction: [[String]: Int] = [:]
        for change in report.untestedChanges {
            let key = [change.functionID.rawValue, change.path, change.functionName]
            if let index = indexByFunction[key] {
                groups[index].changes.append(change)
            } else {
                indexByFunction[key] = groups.count
                groups.append(Group(name: change.functionName, changes: [change]))
            }
        }
        return groups
    }

    private func summary(_ report: FlowCoverageReport) -> String {
        "Untested changes: \(report.untestedChanges.count) of \(counted(report.changedNodeCount, "changed node"))"
    }

    private func notes(_ report: FlowCoverageReport) -> [String] {
        let unknown = report.count(of: .unknown)
        return unknown == 0 ? [] : ["Coverage unknown for \(counted(unknown, "changed node"))."]
    }

    private func location(_ change: UntestedChange) -> String {
        "\(change.path):\(change.line + 1)"
    }

    private func outcome(_ node: NodeCoverage) -> String {
        "\(node.state.rawValue), \(node.status.displayName)"
    }

    private func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    /// The label on one line, with runs of whitespace as one space, cut to `labelLimit` terminal columns.
    private func label(_ text: String) -> String {
        DisplayWidth.truncate(
            text.split(whereSeparator: \.isWhitespace).joined(separator: " "),
            toWidth: Self.labelLimit
        )
    }

    private func code(_ text: String) -> String {
        FlowWalkthrough.code(text)
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]

    /// `text` on one line with Markdown's inline punctuation escaped, so a path such as `my_file*.ts` reads as
    /// written instead of turning into emphasis, a link or HTML.
    private func escaped(_ text: String) -> String {
        var result = ""
        for character in text.split(whereSeparator: \.isNewline).joined(separator: " ") {
            if Self.markdownPunctuation.contains(character) {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }
}
