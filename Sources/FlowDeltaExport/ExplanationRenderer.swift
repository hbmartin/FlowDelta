import FlowDeltaCore
import Foundation

/// Renders an explanation as a text tree, Markdown lists or JSON.
///
/// Text and Markdown share one tree: for a location, the side its line was read on; the function, with its change,
/// classifications, node counts, top triggers and concern; then the node, with its state, match, noise, causes,
/// the nodes it affects, its slices, coverage, changed paths and walkthrough steps. Text draws the tree with `├─`,
/// `└─` and `│`, as Nx and pnpm draw dependency trees; Markdown nests it as lists under a `##` heading. Children keep
/// the explanation's order, so causes follow their triggers' reading order, then ID.
///
/// Lines are 1-based, and a line only the base has, or that the explanation read in the base, is a "base line".
/// Statement labels are shown on one line as code spans, with control characters escaped and then cut to
/// `labelLimit` terminal columns, escapes included and never split. Function names and paths are never cut, and are
/// code spans in Markdown only. Walkthrough narrations are shown whole, as the walkthrough writes them for the
/// review view. Every line has its control and bidirectional formatting characters escaped, as table output does,
/// and Markdown escapes its inline punctuation outside code spans.
public struct ExplanationRenderer: Sendable {
    /// The most terminal columns a label takes; longer labels end in "…".
    static let labelLimit = 60

    public init() {}

    /// Plain text, ending in a newline.
    public func text(_ explanation: FlowExplanation) -> String {
        let range = "\(explanation.base.value)..\(explanation.target.value)"
        let header = "Explanation of \(Self.render(subject(of: explanation), markdown: false)) for \(range) "
            + "(\(explanation.noise.rawValue))"
        let lines = [header] + Self.draw(branches(for: explanation), prefix: "")
        return lines.map(TextTable.escapingControlCharacters).joined(separator: "\n") + "\n"
    }

    /// A Markdown section headed `## Explanation of …`, ending in a newline.
    public func markdown(_ explanation: FlowExplanation) -> String {
        let range = FlowWalkthrough.code("\(explanation.base.value)..\(explanation.target.value)")
        var lines = [
            "## Explanation of \(Self.render(subject(of: explanation), markdown: true))",
            "",
            "Revisions \(range), noise policy \(Self.escaped(explanation.noise.rawValue))."
        ]
        lines.append("")
        lines += Self.list(branches(for: explanation), depth: 0)
        return lines.map(TextTable.escapingControlCharacters).joined(separator: "\n") + "\n"
    }

    /// Pretty-printed JSON with sorted keys, ending in a newline.
    public func json(_ explanation: FlowExplanation) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let rendered = try String(data: encoder.encode(explanation), encoding: .utf8) else {
            throw FlowDeltaExportError.stringEncoding
        }
        return rendered + "\n"
    }

    // MARK: Tree

    /// A run of text in a tree line, rendered differently in text and Markdown.
    enum Part {
        /// Prose: as written in text, with inline punctuation escaped in Markdown.
        case text(String)
        /// A statement label or symbol: a shortened code span in both.
        case code(String)
        /// A function name or path: as written in text, a code span in Markdown.
        case name(String)
        /// Text that is already Markdown, such as a walkthrough narration: as written in both.
        case markdown(String)
    }

    /// One line of the tree and the lines under it.
    struct Branch {
        /// The line's label, such as `Coverage`, written before its parts.
        var title: String?
        var parts: [Part] = []
        var children: [Branch] = []
    }

    private func subject(of explanation: FlowExplanation) -> [Part] {
        explanation.node.map { [.code($0.label)] } ?? [.name(explanation.function.name)]
    }

    /// The tree's lines in text, each child drawn under its parent with box-drawing connectors.
    private static func draw(_ branches: [Branch], prefix: String) -> [String] {
        branches.enumerated().flatMap { index, branch -> [String] in
            let isLast = index == branches.count - 1
            let drawn = prefix + (isLast ? "└─ " : "├─ ") + line(branch, markdown: false)
            return [drawn] + draw(branch.children, prefix: prefix + (isLast ? "   " : "│  "))
        }
    }

    /// The tree's lines in Markdown, as nested lists indented two spaces a level.
    private static func list(_ branches: [Branch], depth: Int) -> [String] {
        branches.flatMap { branch -> [String] in
            let item = String(repeating: "  ", count: depth) + "- " + line(branch, markdown: true)
            return [item] + list(branch.children, depth: depth + 1)
        }
    }

    private static func line(_ branch: Branch, markdown: Bool) -> String {
        let body = render(branch.parts, markdown: markdown)
        guard let title = branch.title else { return body }
        if markdown {
            return body.isEmpty ? "**\(escaped(title))**" : "**\(escaped(title)):** \(body)"
        }
        return body.isEmpty ? title : "\(title): \(body)"
    }

    private static func render(_ parts: [Part], markdown: Bool) -> String {
        var rendered = ""
        for part in parts {
            switch part {
            case let .text(text):
                rendered += markdown ? escaped(text) : oneLine(text)
            case let .code(label):
                rendered += FlowWalkthrough.code(shortened(label))
            case let .name(name):
                rendered += markdown ? FlowWalkthrough.code(name) : oneLine(name)
            case let .markdown(text):
                rendered += oneLine(text)
            }
        }
        return rendered
    }

    // MARK: Text

    /// The label on one line, with runs of whitespace as one space and control characters escaped, cut to
    /// `labelLimit` columns between characters, so an escape is kept whole or left out.
    static func shortened(_ label: String) -> String {
        let text = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let escaped = TextTable.escapingControlCharacters(text)
        guard DisplayWidth.columns(of: escaped) > labelLimit else { return escaped }
        let available = labelLimit - DisplayWidth.columns(of: DisplayWidth.ellipsis)
        var result = ""
        var used = 0
        for character in text {
            let piece = TextTable.escapingControlCharacters(String(character))
            let width = DisplayWidth.columns(of: piece)
            guard used + width <= available else { break }
            result += piece
            used += width
        }
        return result + DisplayWidth.ellipsis
    }

    private static func oneLine(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]

    /// `text` on one line with Markdown's inline punctuation escaped.
    static func escaped(_ text: String) -> String {
        var result = ""
        for character in oneLine(text) {
            if markdownPunctuation.contains(character) {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }
}

// MARK: Branches

extension ExplanationRenderer {
    /// The location's branch for a location, the function's, then the node's when the explanation has one.
    func branches(for explanation: FlowExplanation) -> [Branch] {
        let side = explanation.side
        let location = locationBranch(explanation).map { [$0] } ?? []
        let node = explanation.node.map { [nodeBranch($0, side: side)] } ?? []
        return location + [functionBranch(explanation.function, side: side)] + node
    }

    /// The line a location query named and the side it was read on, saying why when the base stood in for the target.
    private func locationBranch(_ explanation: FlowExplanation) -> Branch? {
        guard case let .location(path, line, asked) = explanation.query, let side = explanation.side else {
            return nil
        }
        var parts: [Part] = [.name("\(path):\(line)"), .text(" in the \(side.rawValue)")]
        if side == .base, asked == nil {
            parts.append(.text(", as no target function covers the line"))
        }
        return Branch(title: "Location", parts: parts)
    }

    private func functionBranch(_ function: FlowFunctionExplanation, side: FlowExplainSide?) -> Branch {
        let change = function.change
        var children = [Branch(title: "Change", parts: changeParts(change))]
        if !function.classifications.isEmpty {
            let names = function.classifications.map(\.rawValue).joined(separator: ", ")
            children.append(Branch(title: "Classifications", parts: [.text(names)]))
        }
        children.append(Branch(title: "Nodes", parts: [.text(Self.counts(function.counts))]))
        if function.hiddenNodeCount > 0 {
            children.append(Branch(
                title: "Hidden as noise",
                parts: [.text(Self.counted(function.hiddenNodeCount, "node"))]
            ))
        }
        let listed = function.triggers.count
        let total = function.triggerCount
        children.append(Branch(
            title: "Triggers",
            parts: total == 0 ? [.text("none")] : listed < total ? [.text("\(listed) of \(total)")] : [],
            children: function.triggers.map { trigger in
                let bases = Self.joined(trigger.bases.map(\.rawValue))
                let effect = " affects \(Self.counted(trigger.affectedCount, "node")) by \(bases)"
                return Branch(parts: reference(
                    trigger.label, id: trigger.nodeID, state: trigger.state, new: trigger.newLine, old: trigger.oldLine
                ) + [.text(effect)])
            }
        ))
        if let concern = function.concern {
            children.append(Branch(title: "Concern", parts: [.text("\(concern.title) (\(concern.kind.rawValue))")]))
        }
        return Branch(
            title: "Function",
            parts: [.name(function.name)] + declaration(of: function, side: side),
            children: children
        )
    }

    /// Where the function is declared: in the base when the explanation was read there or the target lacks it,
    /// otherwise in the target.
    private func declaration(of function: FlowFunctionExplanation, side: FlowExplainSide?) -> [Part] {
        let change = function.change
        let onBase = (side == .base || change.newLine == nil) && change.oldLine != nil
        let path = onBase ? change.oldPath ?? function.path : function.path
        guard !path.isEmpty else { return [] }
        let line = onBase ? change.oldLine : change.newLine
        return [.text(" at "), .name(line.map { "\(path):\($0 + 1)" } ?? path)]
            + (onBase ? [.text(" in the base")] : [])
    }

    /// The change's kind, where it came from when its name or path changed, and how it was matched.
    private func changeParts(_ change: FlowExplainEntityChange) -> [Part] {
        var parts: [Part] = [.text(change.kind.rawValue)]
        let renamed = change.oldName != nil && change.newName != nil && change.oldName != change.newName
        if renamed, let old = change.oldName {
            parts += [.text(" from "), .name(old)]
        }
        if let old = change.oldPath, let new = change.newPath, old != new {
            parts += [.text(renamed ? " in " : " from "), .name(old)]
        }
        if let confidence = change.confidence {
            parts.append(.text(", matched by \(confidence.tier.rawValue) \(Self.score(confidence.score))"))
        }
        return parts
    }

    private func nodeBranch(_ node: FlowNodeExplanation, side: FlowExplainSide?) -> Branch {
        var state = node.state.rawValue
        if node.state != node.reportedState {
            state += ", reported \(node.reportedState.rawValue)"
        }
        var children: [Branch] = []
        if let old = node.oldLabel {
            children.append(Branch(title: "Was", parts: [.code(old)]))
        }
        if let confidence = node.confidence {
            let match = "\(confidence.tier.rawValue) \(Self.score(confidence.score))"
            children.append(Branch(title: "Match", parts: [.text(match)]))
        }
        children.append(Branch(title: "Noise", parts: [.text(noise(of: node))]))
        children.append(causesBranch(node))
        children.append(Branch(
            title: "Affects",
            parts: [.text(node.affectedNodes.isEmpty ? "no nodes" : Self.counted(node.affectedNodes.count, "node"))],
            children: node.affectedNodes.map { Branch(parts: reference($0)) }
        ))
        children.append(sliceBranch("Forward slice", node.forwardSlice))
        children.append(sliceBranch("Backward slice", node.backwardSlice))
        if let coverage = node.coverage {
            children.append(Branch(title: "Coverage", parts: [.text(Self.coverage(coverage))]))
        }
        if let paths = node.paths {
            children.append(Branch(title: "Paths", parts: [.text(Self.paths(paths))]))
        }
        children.append(Branch(
            title: "Walkthrough",
            parts: node.steps.isEmpty ? [.text("no step")] : [],
            children: node.steps.map { step in
                Branch(
                    title: step.role == .highlighted ? "Highlighted by" : "Affected by",
                    parts: [.markdown(step.narration)]
                )
            }
        ))
        let line = side == .base && node.oldLine != nil
            ? Self.line(new: nil, old: node.oldLine)
            : Self.line(new: node.newLine, old: node.oldLine)
        let location = line.map { ", \($0)" } ?? ""
        return Branch(
            title: "Node",
            parts: [.code(node.label), .text(" (\(state)\(location))")],
            children: children
        )
    }

    /// The node's noise level, the policies that hide it, and the states other policies show it in.
    private func noise(of node: FlowNodeExplanation) -> String {
        var text = node.noise?.displayName ?? "none"
        let hiding = node.visibility.filter(\.hidden).map(\.policy.rawValue)
        if !hiding.isEmpty {
            text += "; hidden by " + Self.joined(hiding)
        }
        let others = node.visibility.filter { !$0.hidden && $0.state != node.reportedState }
        var states: [DeltaState] = []
        for view in others where !states.contains(view.state) {
            states.append(view.state)
        }
        for state in states {
            let policies = others.filter { $0.state == state }.map(\.policy.rawValue)
            text += "; shown as \(state.rawValue) by " + Self.joined(policies)
        }
        return text
    }

    private func causesBranch(_ node: FlowNodeExplanation) -> Branch {
        guard !node.causes.isEmpty else {
            return Branch(
                title: "Causes",
                parts: [.text(node.causesTruncated ? "not followed past the depth limit" : "none")]
            )
        }
        return Branch(
            title: "Causes",
            parts: node.causesTruncated ? [.text("some chains stop at the depth limit")] : [],
            children: node.causes.map(causeBranch)
        )
    }

    /// The links to the trigger, the trigger, and why its chain ends, with the trigger's own causes under it.
    private func causeBranch(_ cause: FlowExplainCause) -> Branch {
        var parts: [Part] = []
        for (index, link) in cause.links.enumerated() {
            parts += (index == 0 ? [] : [.text("; ")]) + [.text(link.basis.rawValue)]
            if let symbol = link.symbol {
                parts += [.text(" "), .code(symbol)]
            }
            if let mechanism = link.mechanism {
                parts.append(.text(" (\(mechanism.rawValue))"))
            }
        }
        parts.append(.text(" from "))
        parts += reference(cause.label, id: cause.nodeID, state: cause.state, new: cause.newLine, old: cause.oldLine)
        if let end = cause.end.flatMap(Self.ending) {
            parts.append(.text(" — \(end)"))
        }
        return Branch(parts: parts, children: cause.causes.map(causeBranch))
    }

    private static func ending(_ end: FlowExplainChainEnd) -> String? {
        switch end {
        case .changed: nil
        case .unchanged: "the dependency itself changed"
        case .cycle: "cycle"
        case .repeated: "repeated"
        case .depthLimit: "depth limit"
        case .missing: "not in this function"
        }
    }

    private func sliceBranch(_ title: String, _ slice: FlowExplainSlice) -> Branch {
        let changes = slice.changedNodes.isEmpty ? "no changes" : Self.counted(slice.changedNodes.count, "change")
        return Branch(
            title: title,
            parts: [.text("\(Self.counted(slice.nodeCount, "node")), \(changes)")],
            children: slice.changedNodes.map { Branch(parts: reference($0)) }
        )
    }

    private func reference(_ node: FlowExplainNodeReference) -> [Part] {
        reference(node.label, id: node.id, state: node.state, new: node.newLine, old: node.oldLine)
    }

    /// A node's label as a code span with its state and line, such as `` `return 0` (added, line 3) ``, or its ID
    /// when the function has no such node.
    private func reference(_ label: String?, id: StableID, state: DeltaState?, new: Int?, old: Int?) -> [Part] {
        guard let label else { return [.text("node \(id.rawValue)")] }
        let details = [state?.rawValue, Self.line(new: new, old: old)].compactMap(\.self)
        return [.code(label)] + (details.isEmpty ? [] : [.text(" (\(details.joined(separator: ", ")))")])
    }

    // MARK: Wording

    /// `line N` in the target, `base line N` in the base, 1-based.
    private static func line(new: Int?, old: Int?) -> String? {
        if let new {
            return "line \(new + 1)"
        }
        return old.map { "base line \($0 + 1)" }
    }

    private static func counts(_ counts: FlowExplainStateCounts) -> String {
        let states: [DeltaState] = [.added, .removed, .modified, .affected, .retained]
        let parts = states.compactMap { state in
            counts.count(of: state) == 0 ? nil : "\(counts.count(of: state)) \(state.rawValue)"
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ", ")
    }

    private static func coverage(_ coverage: FlowExplainNodeCoverage) -> String {
        guard let lines = coverage.untestedLines, !lines.isEmpty else { return coverage.status.displayName }
        let noun = lines.count == 1 ? "line" : "lines"
        return "\(coverage.status.displayName); untested \(noun) " + lines.map { "\($0 + 1)" }.joined(separator: ", ")
    }

    private static func paths(_ paths: FlowExplainPaths) -> String {
        let count = paths.changes.count
        var text = if count == 0 {
            "no changed path passes the node"
        } else {
            (count == 1 ? "1 changed path passes" : "\(count) changed paths pass") + " the node: "
                + FlowPathChangeKind.allCases.compactMap { kind in
                    let matching = paths.changes.count { $0.kind == kind }
                    return matching == 0 ? nil : "\(matching) \(kind.rawValue)"
                }.joined(separator: ", ")
        }
        if paths.truncated {
            text += "; the path search was cut short, so some may be missing"
        }
        return text
    }

    /// A match score with two decimals, such as `0.95`.
    private static func score(_ value: Double) -> String {
        let hundredths = Int((min(max(value, 0), 1) * 100).rounded())
        let fraction = hundredths % 100
        return "\(hundredths / 100).\(fraction < 10 ? "0" : "")\(fraction)"
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    /// `a`, `a and b`, or `a, b and c`.
    private static func joined(_ items: [String]) -> String {
        guard let last = items.last, items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }
}
