/// A path change in one line, as every rendering of a path delta writes it: FlowDeltaExport's `PathDeltaRenderer`
/// lists it under its function, and the review view's Paths pop-up offers it as a path to highlight.
///
/// A route is the change's decisions and branches joined with ` → `, then where the path ends, such as
/// ``+ `guard !items.isEmpty` else → `return 0` ``. A path that starts at a loop header begins with "from" and the
/// header, and a retargeted path ends with where it used to end. Statement and branch labels are shown on one line,
/// cut to `labelLimit` terminal columns, statements as code spans.
package enum FlowPathRouteText {
    /// The most terminal columns a label takes; longer labels end in "…".
    package static let labelLimit = 60

    /// The kind's marker: `+` added, `−` removed, `~` retargeted and `±` modified.
    package static func marker(for kind: FlowPathChangeKind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .retargeted: "~"
        case .modified: "±"
        }
    }

    /// The change's decisions and branches, then where it ends; a retargeted path adds where it used to end.
    /// `branchText` rewrites each branch named by its label or edge kind, such as for Markdown escaping; switch cases
    /// are code spans and are left alone.
    package static func route(of change: FlowPathChange, branchText: (String) -> String = { $0 }) -> String {
        var labels: [StableID: String] = [:]
        for step in change.steps where labels[step.nodeID] == nil {
            labels[step.nodeID] = step.label
        }
        let signature = change.signature
        let lastDecision = signature.decisions.last?.nodeID
        var parts: [String] = signature.decisions.enumerated().map { index, decision in
            let taken = branch(decision.branch, branchText: branchText)
            let isStart = index == 0 && !signature.startsAtEntry && decision.nodeID == signature.start
            return isStart ? taken : "\(code(labels[decision.nodeID])) \(taken)"
        }
        parts.append(ending(change.terminal, lastDecision: lastDecision, labels: labels))
        var text = parts.joined(separator: " → ")
        if !signature.startsAtEntry {
            let startLabel = labels[signature.start]
                ?? (change.terminal.headerID == signature.start ? change.terminal.headerLabel : nil)
            text = "from \(code(startLabel)): " + text
        }
        if let old = change.oldTerminal {
            let oldDecision = (change.oldSignature ?? signature).decisions.last?.nodeID
            text += " (was \(ending(old, lastDecision: oldDecision, labels: labels)))"
        }
        return text
    }

    /// A code span of a statement label, shortened.
    package static func code(_ label: String?) -> String {
        FlowWalkthrough.code(shortened(label ?? ""))
    }

    /// The label on one line, with runs of whitespace as one space, cut to `labelLimit` columns.
    package static func shortened(_ label: String) -> String {
        TerminalText.truncate(label.split(whereSeparator: \.isWhitespace).joined(separator: " "), toWidth: labelLimit)
    }

    // MARK: Private

    /// Where a path ends: its last statement, unless that is its last decision, then how it leaves.
    private static func ending(
        _ terminal: FlowPathTerminal,
        lastDecision: StableID?,
        labels: [StableID: String]
    ) -> String {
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
    private static func branch(_ branch: FlowPathBranch, branchText: (String) -> String) -> String {
        if branch.kind == .switchCase, let label = branch.label {
            return code(label)
        }
        return branchText(branch.label.map(shortened) ?? branchName(branch.kind))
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
}
