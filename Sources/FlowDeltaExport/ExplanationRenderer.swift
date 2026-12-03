import FlowDeltaCore
import Foundation

/// Renders an explanation as a text tree, Markdown lists or JSON.
///
/// Text and Markdown share one tree, FlowDeltaCore's explanation outline, which the review view's Explain popover
/// shows too: for a location, the side its line was read on; the function, with its change, classifications, node
/// counts, top triggers and concern; then the node, with its state, match, noise, causes, the nodes it affects, its
/// slices, coverage, changed paths and walkthrough steps. Text draws the tree with `├─`, `└─` and `│`, as Nx and
/// pnpm draw dependency trees; Markdown nests it as lists under a `##` heading. Children keep the explanation's order,
/// so causes follow their triggers' reading order, then ID.
///
/// Lines are 1-based, and a line only the base has, or that the explanation read in the base, is a "base line".
/// Statement labels are shown on one line as code spans, with control characters escaped and then cut to
/// `labelLimit` terminal columns, escapes included and never split. Function names and paths are never cut, and are
/// code spans in Markdown only. Walkthrough narrations are shown whole, as the walkthrough writes them for the
/// review view. Every line has its control and bidirectional formatting characters escaped, as table output does,
/// and Markdown escapes its inline punctuation outside code spans.
public struct ExplanationRenderer: Sendable {
    /// The most terminal columns a label takes; longer labels end in "…".
    static let labelLimit = FlowExplanationOutline.labelLimit

    public init() {}

    /// Plain text, ending in a newline.
    public func text(_ explanation: FlowExplanation) -> String {
        FlowExplanationOutline.text(explanation)
    }

    /// A Markdown section headed `## Explanation of …`, ending in a newline.
    public func markdown(_ explanation: FlowExplanation) -> String {
        let range = FlowWalkthrough.code("\(explanation.base.value)..\(explanation.target.value)")
        let subject = FlowExplanationOutline.render(FlowExplanationOutline.subject(of: explanation), markdown: true)
        var lines = [
            "## Explanation of \(subject)",
            "",
            "Revisions \(range), noise policy \(FlowExplanationOutline.escaped(explanation.noise.rawValue))."
        ]
        lines.append("")
        lines += Self.list(FlowExplanationOutline.branches(for: explanation), depth: 0)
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

    /// The tree's lines in Markdown, as nested lists indented two spaces a level.
    private static func list(_ branches: [FlowExplanationOutline.Branch], depth: Int) -> [String] {
        branches.flatMap { branch -> [String] in
            let item = String(repeating: "  ", count: depth) + "- "
                + FlowExplanationOutline.line(branch, markdown: true)
            return [item] + list(branch.children, depth: depth + 1)
        }
    }
}
