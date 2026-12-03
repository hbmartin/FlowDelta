import FlowDeltaCore

/// A path change in one line, as the path delta's plain-text rendering (`PathDeltaRenderer` in FlowDeltaExport) writes
/// it, from the route text both share in FlowDeltaCore: a kind marker (`+` added, `−` removed, `~` retargeted, `±`
/// modified), then the decisions and branches joined with ` → `, then where the path ends, such as
/// ``+ `guard !items.isEmpty` else → `return 0` ``. A path that starts at a loop header begins with "from" and the
/// header, and a retargeted path ends with where it used to end.
///
/// Labels are cut to `labelLimit` columns, and a menu title to `lineLimit`, each ending in "…".
enum ReviewPathText {
    /// The most columns one statement or branch label takes.
    static let labelLimit = FlowPathRouteText.labelLimit
    /// The most columns a menu title takes.
    static let lineLimit = 90

    /// The change's marker and route, cut to `lineLimit`.
    static func title(for change: FlowPathChange) -> String {
        TerminalText.truncate(fullTitle(for: change), toWidth: lineLimit)
    }

    /// The change's marker and route in full, with each label cut to `labelLimit`.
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
        FlowPathRouteText.route(of: change)
    }
}
