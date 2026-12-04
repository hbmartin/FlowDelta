import FlowDeltaCore

/// A path change in one line for the Paths pop-up, from the route text the path delta's rendering
/// (`PathDeltaRenderer` in FlowDeltaExport) shares in FlowDeltaCore: a kind marker (`+` added, `−` removed, `~`
/// retargeted, `±` modified), then the decisions and branches joined with ` → `, then where the path ends, such as
/// "+ guard !items.isEmpty else → return 0". A menu does not render code spans, so statements are plain text. A path
/// that starts at a loop header begins with "from" and the header, and a retargeted path ends with where it used to
/// end.
///
/// A menu title keeps its current ending when it must leave part of the route out. Its tooltip and
/// accessibility value have the whole route.
enum ReviewPathText {
    /// The most columns a menu title takes.
    static let lineLimit = 90

    /// The change's marker and route, with space kept for the current ending.
    static func title(for change: FlowPathChange) -> String {
        let full = fullTitle(for: change)
        guard TerminalText.columns(of: full) > lineLimit else { return full }
        let marker = FlowPathRouteText.marker(for: change.kind)
        let parts = FlowPathRouteText.routeParts(of: change, style: .plain)
        guard !parts.approach.isEmpty else {
            return TerminalText.truncate("\(marker) \(parts.terminal)", toWidth: lineLimit)
        }
        let separator = parts.approach.hasSuffix(" → ") ? " → " : " "
        let terminal = TerminalText.truncate(parts.terminal, toWidth: lineLimit - 6)
        let leadWidth = lineLimit - TerminalText.columns(of: separator + terminal)
        let approach = String(parts.approach.dropLast(separator.count))
        let lead = TerminalText.truncate("\(marker) " + approach, toWidth: leadWidth)
        return lead + separator + terminal
    }

    /// The change's marker and route in full.
    static func fullTitle(for change: FlowPathChange) -> String {
        "\(FlowPathRouteText.marker(for: change.kind)) \(route(of: change))"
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

    /// The change's decisions and branches, then where it ends; a retargeted path adds where it used to end.
    static func route(of change: FlowPathChange) -> String {
        FlowPathRouteText.route(of: change, style: .plain, limitLabels: false)
    }
}
