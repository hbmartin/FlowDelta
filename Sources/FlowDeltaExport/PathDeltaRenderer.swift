import FlowDeltaCore
import Foundation

/// Renders a path delta report as plain text, Markdown or JSON.
///
/// Text and Markdown name the revision range and say once that paths come from syntax alone, then list each function
/// with changed paths or diagnostics, by path and name: its path counts and change counts, one line per path change
/// in report order, and its diagnostics. Functions without either are counted at the end.
///
/// A path line is its decisions and branches joined with ` → `, then where it ends, such as
/// ``+ `guard !items.isEmpty` else → `return 0` ``. Text marks kinds with `+` added, `−` removed, `~` retargeted and
/// `±` modified; Markdown names them. A path that starts at a loop header begins with "from" and the header.
/// Statement and branch labels are shown on one line, cut to `labelLimit` terminal columns, statements as code spans;
/// revisions, function names and paths are never cut. Text escapes control characters for the terminal.
public struct PathDeltaRenderer: Sendable {
    /// The most terminal columns a label takes; longer labels end in "…".
    static let labelLimit = 60

    public init() {}

    /// Plain text, ending in a newline.
    public func text(_ report: FlowPathDeltaReport) -> String {
        var blocks = [["Path changes for \(report.base.value)..\(report.target.value)", report.note]]
        let listed = listedFunctions(report)
        for function in listed {
            let header = function.path.isEmpty ? function.displayName : "\(function.displayName) in \(function.path)"
            var lines = [header, "  " + summary(function)]
            lines += function.paths.map { "  \(Self.marker(for: $0.kind)) \(route(of: $0))" }
            lines += function.diagnostics.map { "  Note: \($0.message)" }
            blocks.append(lines)
        }
        blocks.append(closing(report, listedCount: listed.count))
        return blocks.filter { !$0.isEmpty }.map { block in
            block.map(TextTable.escapingControlCharacters).joined(separator: "\n")
        }.joined(separator: "\n\n") + "\n"
    }

    /// A Markdown section headed `## Path changes`, ending in a newline.
    public func markdown(_ report: FlowPathDeltaReport) -> String {
        let range = FlowWalkthrough.code("\(report.base.value)..\(report.target.value)")
        var lines = ["## Path changes", "", "Revisions \(range). \(escaped(report.note))"]
        let listed = listedFunctions(report)
        for function in listed {
            let name = FlowWalkthrough.code(function.displayName)
            let path = FlowWalkthrough.code(function.path)
            lines += ["", function.path.isEmpty ? "### \(name)" : "### \(name) in \(path)"]
            lines += ["", escaped(summary(function))]
            if !function.paths.isEmpty {
                lines.append("")
                lines += function.paths.map { "- **\(Self.title(for: $0.kind)):** \(route(of: $0, markdown: true))" }
            }
            for (index, diagnostic) in function.diagnostics.enumerated() {
                lines += [index == 0 ? "" : ">", "> **Note:** \(escaped(diagnostic.message))"]
            }
        }
        for line in closing(report, listedCount: listed.count) {
            lines += ["", escaped(line)]
        }
        return lines.map(TextTable.escapingControlCharacters).joined(separator: "\n") + "\n"
    }

    /// Pretty-printed JSON with sorted keys, ending in a newline.
    public func json(_ report: FlowPathDeltaReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let rendered = try String(data: encoder.encode(report), encoding: .utf8) else {
            throw FlowDeltaExportError.stringEncoding
        }
        return rendered + "\n"
    }

    // MARK: Parts

    /// The functions with changed paths or diagnostics, by path, display name and ID.
    private func listedFunctions(_ report: FlowPathDeltaReport) -> [FlowPathDelta] {
        report.functions.filter { !$0.paths.isEmpty || !$0.diagnostics.isEmpty }.sorted { lhs, rhs in
            (lhs.path, lhs.displayName, lhs.id) < (rhs.path, rhs.displayName, rhs.id)
        }
    }

    /// What follows the listed functions: how many others have no changed paths, if any.
    private func closing(_ report: FlowPathDeltaReport, listedCount: Int) -> [String] {
        let others = report.functions.count - listedCount
        if listedCount == 0 {
            return ["No function has changed paths."]
        }
        return switch others {
        case 0: []
        case 1: ["1 other function has no changed paths."]
        default: ["\(others) other functions have no changed paths."]
        }
    }

    /// The path counts and how many changes of each kind, such as `Paths: 3 old, 4 new. Changed: 1 added.` When the
    /// limit left changes out, the kinds count them all and say how many are shown:
    /// `Changed, 64 of 120 shown: 100 added, 20 modified.`
    private func summary(_ function: FlowPathDelta) -> String {
        let counts = [
            function.pathCounts.old.map { "\(Self.count($0)) old" },
            function.pathCounts.new.map { "\(Self.count($0)) new" }
        ].compactMap(\.self)
        let totals = function.changeCounts
        let changed = FlowPathChangeKind.allCases.compactMap { kind -> String? in
            let count = totals.count(of: kind)
            return count == 0 ? nil : "\(count) \(kind.rawValue)"
        }
        let shown = totals.total > function.paths.count ? ", \(function.paths.count) of \(totals.total) shown" : ""
        let changes = "Changed\(shown): " + (changed.isEmpty ? "none" : changed.joined(separator: ", ")) + "."
        return counts.isEmpty ? changes : "Paths: \(counts.joined(separator: ", ")). \(changes)"
    }

    private static func count(_ value: Int) -> String {
        value == Int.max ? "\(value) or more" : "\(value)"
    }

    static func marker(for kind: FlowPathChangeKind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .retargeted: "~"
        case .modified: "±"
        }
    }

    private static func title(for kind: FlowPathChangeKind) -> String {
        switch kind {
        case .added: "Added"
        case .removed: "Removed"
        case .retargeted: "Retargeted"
        case .modified: "Modified"
        }
    }

    // MARK: Routes

    /// The change's decisions and branches, then where it ends; a retargeted path adds where it used to end.
    private func route(of change: FlowPathChange, markdown: Bool = false) -> String {
        var labels: [StableID: String] = [:]
        for step in change.steps where labels[step.nodeID] == nil {
            labels[step.nodeID] = step.label
        }
        let signature = change.signature
        let lastDecision = signature.decisions.last?.nodeID
        var parts: [String] = signature.decisions.enumerated().map { index, decision in
            let branch = branch(decision.branch, markdown: markdown)
            let isStart = index == 0 && !signature.startsAtEntry && decision.nodeID == signature.start
            return isStart ? branch : "\(code(labels[decision.nodeID])) \(branch)"
        }
        parts.append(ending(change.terminal, lastDecision: lastDecision, labels: labels))
        var route = parts.joined(separator: " → ")
        if !signature.startsAtEntry {
            let startLabel = labels[signature.start]
                ?? (change.terminal.headerID == signature.start ? change.terminal.headerLabel : nil)
            route = "from \(code(startLabel)): " + route
        }
        if let old = change.oldTerminal {
            let oldDecision = (change.oldSignature ?? signature).decisions.last?.nodeID
            route += " (was \(ending(old, lastDecision: oldDecision, labels: labels)))"
        }
        return route
    }

    /// Where a path ends: its last statement, unless that is its last decision, then how it leaves.
    private func ending(_ terminal: FlowPathTerminal, lastDecision: StableID?, labels: [StableID: String]) -> String {
        let statement = terminal.lastStatementID.flatMap { $0 == lastDecision ? nil : code(labels[$0]) }
        let leaving: String? = switch terminal.kind {
        case .exit: statement == nil ? "exit" : nil
        case .errorExit: "error exit"
        case .loopBack: "back to \(code(terminal.headerLabel))"
        case .deadEnd: "stops"
        }
        return [statement, leaving].compactMap(\.self).joined(separator: " → ")
    }

    /// A switch case as a code span, another label on one line and cut like a statement, or else the edge kind.
    private func branch(_ branch: FlowPathBranch, markdown: Bool) -> String {
        if branch.kind == .switchCase, let label = branch.label {
            return code(label)
        }
        let text = branch.label.map(Self.shortened) ?? Self.branchName(branch.kind)
        return markdown ? escaped(text) : text
    }

    private static func branchName(_ kind: FlowEdgeKind) -> String {
        switch kind {
        case .fallthrough: "next"
        case .conditionTrue: "true"
        case .conditionFalse: "false"
        case .switchCase: "case"
        case .loopBack: "repeat"
        case .breakFlow: "break"
        case .continueFlow: "continue"
        case .returnFlow: "return"
        case .throwFlow: "throws"
        case .deferredFlow: "defer"
        case .catchFlow: "catch"
        case .dataDependency: "data"
        }
    }

    // MARK: Text

    /// A code span of a statement label, shortened.
    private func code(_ label: String?) -> String {
        FlowWalkthrough.code(Self.shortened(label ?? ""))
    }

    /// The label on one line, with runs of whitespace as one space, cut to `labelLimit` columns.
    private static func shortened(_ label: String) -> String {
        DisplayWidth.truncate(label.split(whereSeparator: \.isWhitespace).joined(separator: " "), toWidth: labelLimit)
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]

    /// `text` on one line with Markdown's inline punctuation escaped.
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
