import FlowDeltaCore

/// How text output marks what changed. Only the table format uses it.
public enum TerminalStyle: String, CaseIterable, Hashable, Sendable {
    /// Plain text, for files, pipes and terminals without color.
    case plain
    /// ANSI SGR colors, for a terminal that shows them.
    case ansi

    /// `text` in the color for `kind`: green added, red removed, yellow modified, cyan moved, blue renamed and dim
    /// unchanged. The plain style and empty text return `text` unchanged.
    public func paint(_ text: String, for kind: EntityChangeKind) -> String {
        guard self == .ansi, !text.isEmpty else { return text }
        return "\u{1B}[\(kind.selectGraphicRendition)m\(text)\u{1B}[0m"
    }
}

private extension EntityChangeKind {
    /// The SGR parameter for the kind's color.
    var selectGraphicRendition: String {
        switch self {
        case .added: "32"
        case .removed: "31"
        case .modified: "33"
        case .moved: "36"
        case .renamed: "34"
        case .unchanged: "2"
        }
    }
}
