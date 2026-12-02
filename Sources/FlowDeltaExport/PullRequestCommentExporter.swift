import FlowDeltaCore
import Foundation

/// A pull request comment in GitHub-flavored Markdown: a summary of the revision, a table of its changed entities, a
/// table of each changed function's node states, and scoped Mermaid diagrams (``ScopedMermaid``) of the most changed
/// functions.
///
/// The comment starts with ``marker``, so a bot can find and update its earlier comment instead of adding another.
/// It is at most `maximumCharacters` UTF-16 code units, at least as many as it has Unicode scalars, so it fits
/// GitHub's 65,536-character limit at the default. When the sections do not all fit, each is cut in order, entity
/// rows first: a section keeps its leading rows or diagrams while they fit, leaving room for every later section's
/// heading, and ends with a `… N more` line for the rest.
public struct PullRequestCommentExporter: Sendable {
    /// The HTML comment the comment starts with.
    public static let marker = "<!-- flowdelta:pr-comment -->"

    /// The most UTF-16 code units the comment has. Budgets below 1,000 are raised to 1,000.
    public var maximumCharacters: Int
    /// How many functions get a diagram: those with the most added, removed and modified nodes, then the most
    /// affected nodes, then in triage order.
    public var diagramCount: Int
    /// How the diagrams are drawn.
    public var mermaid: ScopedMermaid

    public init(maximumCharacters: Int = 60000, diagramCount: Int = 3, mermaid: ScopedMermaid = ScopedMermaid()) {
        self.maximumCharacters = max(maximumCharacters, 1000)
        self.diagramCount = max(diagramCount, 0)
        self.mermaid = mermaid
    }

    /// The comment for `report` as `options` shows its noise and orders its entities and functions. Unchanged
    /// entities are never listed.
    public func render(_ report: RevisionFlowDeltaReport, options: FlowDeltaExportOptions = .default) -> String {
        let context = ExportContext(report: report, options: options)
        var comment = CommentBudget(limit: maximumCharacters)
        comment.append(header(context))
        let sections = [entitySection(context), functionSection(context), diagramSection(context)].compactMap(\.self)
        if sections.isEmpty {
            comment.append(["", "No entity changes."])
        }
        for (index, section) in sections.enumerated() {
            comment.write(section, reserving: sections[(index + 1)...].reduce(0) { $0 + $1.reserve })
        }
        guard comment.used <= maximumCharacters else {
            return [Self.marker, "## FlowDelta", "", "The report is too large for a comment."].joined(separator: "\n")
                + "\n"
        }
        return comment.text
    }

    private func header(_ context: ExportContext) -> [String] {
        let report = context.report
        let files = report.files.count == 1 ? "source file" : "source files"
        let counts = [EntityChangeKind.added, .removed, .modified, .moved, .renamed]
            .map { "**\(report.count(of: $0))** \($0.rawValue)" }
        var lines = [
            Self.marker,
            "## FlowDelta",
            "",
            "\(Self.code(report.base.value, limit: 80)) → \(Self.code(report.target.value, limit: 80))",
            "",
            (["**\(report.files.count)** \(files)"] + counts).joined(separator: " · ")
        ]
        if !context.notes.isEmpty {
            lines.append("")
            lines.append(contentsOf: context.notes.map { "> \($0)" })
        }
        return lines
    }

    private func entitySection(_ context: ExportContext) -> CommentSection? {
        let entries = FlowTriage.sections(for: context.report, groupsByConcern: context.options.groupByConcern)
            .flatMap(\.entries)
            .filter { $0.change.kind != .unchanged }
        guard !entries.isEmpty else { return nil }
        return CommentSection(
            title: ["", "### Changed entities"],
            header: ["", "| Change | Entity | Path |", "| --- | --- | --- |"],
            items: entries.map { entry in
                let entity = entry.change.new ?? entry.change.old
                let name = Self.tableCode(entity?.qualifiedName ?? "<unknown>")
                return [
                    "| \(entry.change.kind.rawValue) | \(name) | \(Self.tableCode(entity?.path ?? entry.file.path)) |"
                ]
            },
            noun: "entities"
        )
    }

    private func functionSection(_ context: ExportContext) -> CommentSection? {
        let functions = context.functions.filter { $0.nodes.contains { $0.state != .retained } }
        guard !functions.isEmpty else { return nil }
        return CommentSection(
            title: ["", "### Functions"],
            header: ["", "| Function | Added | Removed | Modified | Affected |", "| --- | ---: | ---: | ---: | ---: |"],
            items: functions.map { function in
                let counts = Self.states.map { String(function.count(of: $0)) }
                return ["| \(Self.tableCode(function.displayName)) | " + counts.joined(separator: " | ") + " |"]
            },
            noun: "functions"
        )
    }

    private func diagramSection(_ context: ExportContext) -> CommentSection? {
        let ranked = context.functions.enumerated()
            .filter { $0.element.nodes.contains { $0.state != .retained } }
            .map { index, function in
                let changed = function.nodes.count { $0.isChanged }
                return (key: (-changed, -function.count(of: .affected), index), function: function)
            }
            .sorted { $0.key < $1.key }
            .prefix(diagramCount)
        guard !ranked.isEmpty else { return nil }
        return CommentSection(
            title: ["", "### Control flow"],
            header: [],
            items: ranked.map { _, function in
                let counts = zip(Self.states, Self.states.map(function.count(of:)))
                    .map { "\($1) \($0.rawValue)" }
                    .joined(separator: ", ")
                let summary = "<summary><code>\(Self.html(function.displayName))</code>: \(counts)</summary>"
                return ["", "<details>\(summary)", "", "```mermaid"]
                    + mermaid.render([function]).split(separator: "\n").map(String.init)
                    + ["```", "", "</details>"]
            },
            noun: "diagrams"
        )
    }

    private static let states: [DeltaState] = [.added, .removed, .modified, .affected]

    /// `text` as a code span, cut to `limit` grapheme clusters.
    private static func code(_ text: String, limit: Int) -> String {
        FlowWalkthrough.code(text.count > limit ? String(text.prefix(limit - 1)) + DisplayWidth.ellipsis : text)
    }

    /// A code span for a table cell, whose pipes are escaped even inside the span.
    private static func tableCode(_ text: String) -> String {
        FlowWalkthrough.code(text).replacingOccurrences(of: "|", with: "\\|")
    }

    private static func html(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

/// A part of a comment that can be cut: a title, then the header and the items that fit, then a note of the rest.
private struct CommentSection {
    let title: [String]
    /// Lines written before the first item, and only when an item fits, such as a table's header.
    let header: [String]
    /// Each item's lines.
    let items: [[String]]
    /// What the note calls the items.
    let noun: String

    func note(omitting count: Int) -> [String] {
        ["", "… \(count) more \(noun)"]
    }

    /// The most the section needs when no item fits: its title and the note.
    var reserve: Int {
        CommentBudget.length(title) + CommentBudget.length(note(omitting: items.count))
    }
}

/// Comment lines and their length in UTF-16 code units, each line with its line break.
private struct CommentBudget {
    let limit: Int
    private(set) var lines: [String] = []
    private(set) var used = 0

    static func length(_ lines: [String]) -> Int {
        lines.reduce(0) { $0 + $1.utf16.count + 1 }
    }

    var text: String {
        lines.joined(separator: "\n") + "\n"
    }

    mutating func append(_ newLines: [String]) {
        lines.append(contentsOf: newLines)
        used += Self.length(newLines)
    }

    /// Writes `section`'s title, then its items while they fit with `later` left for the sections after it and
    /// room for the note, then the note when an item did not fit.
    mutating func write(_ section: CommentSection, reserving later: Int) {
        append(section.title)
        let noteLength = Self.length(section.note(omitting: section.items.count))
        var written = 0
        for (index, item) in section.items.enumerated() {
            let cost = Self.length(item) + (written == 0 ? Self.length(section.header) : 0)
            let note = index == section.items.count - 1 ? 0 : noteLength
            guard used + cost + note + later <= limit else { break }
            if written == 0 {
                append(section.header)
            }
            append(item)
            written += 1
        }
        if written < section.items.count {
            append(section.note(omitting: section.items.count - written))
        }
    }
}
