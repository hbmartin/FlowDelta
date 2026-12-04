/// A path change in one line, as every rendering of a path delta writes it: FlowDeltaExport's `PathDeltaRenderer`
/// lists it under its function, and the review view's Paths pop-up offers it as a path to highlight.
///
/// A route is the change's decisions and branches joined with ` → `, then where the path ends, such as
/// ``+ `guard !items.isEmpty` else → `return 0` ``. A path that starts at a loop header begins with "from" and the
/// header, and a retargeted path ends with where it used to end. Statement and branch labels are shown on one line,
/// cut to `labelLimit` terminal columns, statements as code spans, or as plain text where code spans do not render,
/// such as a menu.
package enum FlowPathRouteText {
    /// How a route writes a statement label.
    package enum LabelStyle: Sendable {
        /// A code span, as reports write it.
        case codeSpan
        /// The label as it is, for text that does not render Markdown.
        case plain
    }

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
    /// are statement labels and are left alone. `style` says how statement labels are written.
    package static func route(
        of change: FlowPathChange,
        branchText: (String) -> String = { $0 },
        style: LabelStyle = .codeSpan,
        limitLabels: Bool = true
    ) -> String {
        let parts = routeParts(of: change, branchText: branchText, style: style, limitLabels: limitLabels)
        return parts.approach + parts.terminal + (parts.previous.map { " (was \($0))" } ?? "")
    }

    /// The route before its current ending, the ending itself, and the previous ending of a retargeted path.
    package static func routeParts(
        of change: FlowPathChange,
        branchText: (String) -> String = { $0 },
        style: LabelStyle = .codeSpan,
        limitLabels: Bool = true
    ) -> (approach: String, terminal: String, previous: String?) {
        func labelText(_ label: String) -> String {
            limitLabels ? shortened(label) : singleLine(label)
        }
        func statement(_ label: String?) -> String {
            let text = labelText(label ?? "")
            switch style {
            case .codeSpan: return FlowWalkthrough.code(text)
            case .plain: return text.isEmpty ? "\"\"" : text
            }
        }
        var labels: [StableID: String] = [:]
        for step in change.steps where labels[step.nodeID] == nil {
            labels[step.nodeID] = step.label
        }
        let signature = change.signature
        let lastDecision = signature.decisions.last?.nodeID
        let parts: [String] = signature.decisions.enumerated().map { index, decision in
            let taken = branch(decision.branch, branchText: branchText, labelText: labelText, writeStatement: statement)
            let isStart = index == 0 && !signature.startsAtEntry && decision.nodeID == signature.start
            return isStart ? taken : "\(statement(labels[decision.nodeID])) \(taken)"
        }
        let terminal = ending(change.terminal, lastDecision: lastDecision, labels: labels, writeStatement: statement)
        var approach = parts.isEmpty ? "" : parts.joined(separator: " → ") + " → "
        if !signature.startsAtEntry {
            let startLabel = labels[signature.start]
                ?? (change.terminal.headerID == signature.start ? change.terminal.headerLabel : nil)
            approach = "from \(statement(startLabel)): " + approach
        }
        var previous: String?
        if let old = change.oldTerminal {
            let oldDecision = (change.oldSignature ?? signature).decisions.last?.nodeID
            if let oldID = old.lastStatementID, let oldLabel = change.oldTerminalLabel {
                labels[oldID] = oldLabel
            }
            previous = ending(old, lastDecision: oldDecision, labels: labels, writeStatement: statement)
        }
        return (approach, terminal, previous)
    }

    /// The label on one line, with runs of whitespace as one space, cut to `labelLimit` columns.
    package static func shortened(_ label: String) -> String {
        TerminalText.truncate(singleLine(label), toWidth: labelLimit)
    }

    // MARK: Private

    private static func singleLine(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Where a path ends: its last statement, unless that is its last decision, then how it leaves.
    private static func ending(
        _ terminal: FlowPathTerminal,
        lastDecision: StableID?,
        labels: [StableID: String],
        writeStatement: (String?) -> String
    ) -> String {
        let statement = terminal.lastStatementID.flatMap { $0 == lastDecision ? nil : writeStatement(labels[$0]) }
        let leaving: String? = switch terminal.kind {
        case .exit: statement == nil ? "exit" : nil
        case .errorExit: "error exit"
        case .loopBack: "back to \(writeStatement(terminal.headerLabel))"
        case .deadEnd: "stops"
        }
        return [statement, leaving].compactMap(\.self).joined(separator: " → ")
    }

    /// A switch case written as a statement, another label on one line and cut like one, or else the edge kind.
    private static func branch(
        _ branch: FlowPathBranch,
        branchText: (String) -> String,
        labelText: (String) -> String,
        writeStatement: (String?) -> String
    ) -> String {
        if branch.kind == .switchCase, let label = branch.label {
            return writeStatement(label)
        }
        return branchText(branch.label.map(labelText) ?? branchName(branch.kind))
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
