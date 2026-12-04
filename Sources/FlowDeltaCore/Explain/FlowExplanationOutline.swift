/// An explanation as a tree of lines, the shape every rendering of it shares: FlowDeltaExport's
/// `ExplanationRenderer` draws it as text and Markdown, and the review view's Explain popover shows it line by line.
///
/// For a location, the tree starts with the side its line was read on; then the function, with its change,
/// classifications, node counts, top triggers and concern; then the node, with its state, match, noise, causes, the
/// nodes it affects, its slices, coverage, changed paths and walkthrough steps. Children keep the explanation's order,
/// so causes follow their triggers' reading order, then ID. A line that names a node of the function (a trigger, a
/// cause, an affected node or a changed node in a slice) records that node's delta ID.
///
/// Lines are 1-based, and a line only the base has, or that the explanation read in the base, is a "base line".
/// Statement labels are shown on one line as code spans, with control characters escaped and then cut to
/// `labelLimit` terminal columns, escapes included and never split. Function names and paths are never cut, and are
/// code spans in Markdown only. Walkthrough narrations are shown whole, as the walkthrough writes them for the review
/// view. Markdown escapes its inline punctuation outside code spans.
package enum FlowExplanationOutline {
    /// The most terminal columns a label takes; longer labels end in "…".
    package static let labelLimit = 60

    /// A run of text in a line, rendered differently in text and Markdown.
    package enum Part: Hashable, Sendable {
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
    package struct Branch: Hashable, Sendable {
        /// The line's label, such as `Coverage`, written before its parts.
        package var title: String?
        package var parts: [Part]
        package var children: [Branch]
        /// The node delta the line names, when it names a node the function has.
        package var nodeID: StableID?

        package init(title: String? = nil, parts: [Part] = [], children: [Branch] = [], nodeID: StableID? = nil) {
            self.title = title
            self.parts = parts
            self.children = children
            self.nodeID = nodeID
        }
    }

    // MARK: Text

    /// The plain-text tree: a header naming the subject, the revisions and the noise policy, then each branch drawn
    /// under its parent with `├─`, `└─` and `│`, as Nx and pnpm draw dependency trees. Every line has its control
    /// and bidirectional formatting characters escaped.
    package static func textLines(_ explanation: FlowExplanation) -> [String] {
        let lines = [header(of: explanation)] + draw(branches(for: explanation), prefix: "")
        return lines.map(TerminalText.escapingControlCharacters)
    }

    /// `textLines` joined with newlines, ending in one.
    package static func text(_ explanation: FlowExplanation) -> String {
        textLines(explanation).joined(separator: "\n") + "\n"
    }

    /// `Explanation of <subject> for <base>..<target> (<noise policy>)`.
    package static func header(of explanation: FlowExplanation) -> String {
        let range = "\(explanation.base.value)..\(explanation.target.value)"
        return "Explanation of \(render(subject(of: explanation), markdown: false)) for \(range) "
            + "(\(explanation.noise.rawValue))"
    }

    /// The node's label as a code span, or the function's name.
    package static func subject(of explanation: FlowExplanation) -> [Part] {
        explanation.node.map {
            [.code(explanation.side == .base ? $0.oldLabel ?? $0.label : $0.label)]
        } ?? [.name(explanation.function.name)]
    }

    /// The tree's lines in text, each child drawn under its parent with box-drawing connectors.
    package static func draw(_ branches: [Branch], prefix: String) -> [String] {
        branches.enumerated().flatMap { index, branch -> [String] in
            let isLast = index == branches.count - 1
            let drawn = prefix + (isLast ? "└─ " : "├─ ") + line(branch, markdown: false)
            return [drawn] + draw(branch.children, prefix: prefix + (isLast ? "   " : "│  "))
        }
    }

    /// One branch's own line, without connectors: its title, a colon and its parts. Markdown bolds the title.
    package static func line(_ branch: Branch, markdown: Bool) -> String {
        let body = render(branch.parts, markdown: markdown)
        guard let title = branch.title else { return body }
        if markdown {
            return body.isEmpty ? "**\(escaped(title))**" : "**\(escaped(title)):** \(body)"
        }
        return body.isEmpty ? title : "\(title): \(body)"
    }

    package static func render(_ parts: [Part], markdown: Bool) -> String {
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

    /// The label on one line, with runs of whitespace as one space and control characters escaped, cut to
    /// `labelLimit` columns between characters, so an escape is kept whole or left out.
    package static func shortened(_ label: String) -> String {
        TerminalText.escapedLabel(label, toWidth: labelLimit)
    }

    private static func oneLine(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]

    /// `text` on one line with Markdown's inline punctuation escaped.
    package static func escaped(_ text: String) -> String {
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
