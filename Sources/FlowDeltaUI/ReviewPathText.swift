import FlowDeltaCore

/// A path change in one line, as the path delta's plain-text rendering (`PathDeltaRenderer` in FlowDeltaExport) writes
/// it: a kind marker (`+` added, `−` removed, `~` retargeted, `±` modified), then the decisions and branches joined
/// with ` → `, then where the path ends, such as ``+ `guard !items.isEmpty` else → `return 0` ``. A path that starts
/// at a loop header begins with "from" and the header, and a retargeted path ends with where it used to end.
///
/// Labels are cut to `labelLimit` characters, and the whole line to `lineLimit`, each ending in "…".
enum ReviewPathText {
    /// The most characters one statement or branch label takes.
    static let labelLimit = 60
    /// The most characters a menu title takes.
    static let lineLimit = 90

    /// The change's marker and route, cut to `lineLimit`.
    static func title(for change: FlowPathChange) -> String {
        shortened("\(marker(for: change.kind)) \(route(of: change))", toLength: lineLimit)
    }

    /// The change's marker and route in full, with each label cut to `labelLimit`.
    static func fullTitle(for change: FlowPathChange) -> String {
        "\(marker(for: change.kind)) \(route(of: change))"
    }

    static func marker(for kind: FlowPathChangeKind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .retargeted: "~"
        case .modified: "±"
        }
    }

    /// The kind in words, for spoken titles.
    static func name(of kind: FlowPathChangeKind) -> String {
        switch kind {
        case .added: "Added path"
        case .removed: "Removed path"
        case .retargeted: "Retargeted path"
        case .modified: "Modified path"
        }
    }

    // MARK: Routes

    /// The change's decisions and branches, then where it ends; a retargeted path adds where it used to end.
    static func route(of change: FlowPathChange) -> String {
        var labels: [StableID: String] = [:]
        for step in change.steps where labels[step.nodeID] == nil {
            labels[step.nodeID] = step.label
        }
        let signature = change.signature
        let lastDecision = signature.decisions.last?.nodeID
        var parts: [String] = signature.decisions.enumerated().map { index, decision in
            let taken = branch(decision.branch)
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
    private static func branch(_ branch: FlowPathBranch) -> String {
        if branch.kind == .switchCase, let label = branch.label {
            return code(label)
        }
        return branch.label.map { oneLine($0, toLength: labelLimit) } ?? branchName(branch.kind)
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

    /// A code span of a statement label, on one line and cut to `labelLimit`.
    private static func code(_ label: String?) -> String {
        FlowWalkthrough.code(oneLine(label ?? "", toLength: labelLimit))
    }

    /// `text` on one line, with runs of whitespace as one space, cut to `length` characters.
    private static func oneLine(_ text: String, toLength length: Int) -> String {
        shortened(text.split(whereSeparator: \.isWhitespace).joined(separator: " "), toLength: length)
    }

    private static func shortened(_ text: String, toLength length: Int) -> String {
        text.count > length ? String(text.prefix(length - 1)) + "…" : text
    }
}
