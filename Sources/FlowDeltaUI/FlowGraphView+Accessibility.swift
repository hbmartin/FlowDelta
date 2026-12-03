import AppKit
import FlowDeltaCore

/// A region of a displayed graph that assistive apps read as one group.
struct FlowGraphAccessibilityRegion: Hashable {
    /// The region's ID, which names its group element.
    let id: StableID
    let label: String
    /// The drawn nodes in the region. A summary node stands for a collapsed region inside it.
    let nodeIDs: Set<StableID>
}

/// A custom rotor of the graph: the nodes of one kind, in reading order.
enum FlowGraphRotor: CaseIterable, Sendable {
    case added
    case removed
    case modified
    case affected
    /// Changed nodes the tests ran partly or not at all; offered only while some node is badged so.
    case untested

    var label: String {
        switch self {
        case .added: "Added"
        case .removed: "Removed"
        case .modified: "Modified"
        case .affected: "Affected"
        case .untested: "Untested"
        }
    }

    /// Whether a node drawn with `decoration` is a result. Hidden noise is drawn unchanged, so it never is.
    func matches(_ decoration: FlowNodeDecoration?) -> Bool {
        guard let decoration else { return false }
        switch self {
        case .added: return decoration.state == .added
        case .removed: return decoration.state == .removed
        case .modified: return decoration.state == .modified
        case .affected: return decoration.state == .affected
        case .untested:
            return FlowStateCue(decoration).badges.contains { $0 == .untested || $0 == .partlyTested }
        }
    }
}

/// What the graph tells assistive apps, kept between queries: the regions to group, each region's group element, the
/// order the children read in, and the rotors.
@MainActor
final class FlowGraphAccessibilityModel {
    /// The regions the host grouped, until the next display.
    fileprivate(set) var regions: [FlowGraphAccessibilityRegion] = []
    /// Each grouped region's element, kept while the host groups that region so its identity holds across renders.
    fileprivate var groups: [StableID: FlowGraphRegionGroup] = [:]
    /// The elements of the regions grouped before, kept one more time so switching presentations and back keeps them.
    fileprivate var previousGroups: [StableID: FlowGraphRegionGroup] = [:]
    /// The children and the nodes in the order they read, until the graph or its regions change.
    fileprivate var cache: (children: [Any], nodes: [StableID])?
    fileprivate var rotors: [FlowGraphRotor: NSAccessibilityCustomRotor] = [:]
    /// The rotors' search delegates, which the rotors hold weakly.
    fileprivate var searches: [FlowGraphRotorSearch] = []

    /// A new display forgets the regions; the host groups the new graph's nodes again.
    func graphDidChange() {
        regions = []
        cache = nil
    }
}

extension FlowGraphView {
    func configureAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    /// Groups the displayed nodes by region for assistive apps, until the next display. A node in no region given
    /// reads on its own. A region keeps its element while each call names it, and across one call that does not.
    func setAccessibilityRegions(_ regions: [FlowGraphAccessibilityRegion]) {
        var groups: [StableID: FlowGraphRegionGroup] = [:]
        for region in regions {
            let model = accessibilityModel
            let group = model.groups[region.id] ?? model.previousGroups[region.id]
                ?? FlowGraphRegionGroup(regionID: region.id, graph: self)
            group.setAccessibilityLabel(region.label)
            groups[region.id] = group
        }
        accessibilityModel.regions = regions
        accessibilityModel.previousGroups = accessibilityModel.groups.filter { groups[$0.key] == nil }
        accessibilityModel.groups = groups
        accessibilityModel.cache = nil
    }

    /// The displayed nodes top to bottom by layout rank, then left to right, then in source order, then by ID.
    var nodeReadingOrder: [StableID] {
        guard let graph = currentGraph, let layout = currentLayout else { return [] }
        let keyed = graph.nodes.filter { nodeViews[$0.id] != nil }.map { node in
            (key: (layout.ranks[node.id] ?? 0, layout.nodeFrames[node.id]?.midX ?? 0, node.sourceOrder), id: node.id)
        }
        return keyed.sorted { lhs, rhs in lhs.key == rhs.key ? lhs.id < rhs.id : lhs.key < rhs.key }.map(\.id)
    }

    /// The nodes in the order assistive apps read them: each group's nodes where the group reads.
    var accessibilityNodeOrder: [StableID] {
        accessibilityContent().nodes
    }

    /// The graph's children: region groups and the nodes outside them, each where its first node reads; a group's
    /// children are its nodes in reading order. The same elements return until the graph or its regions change.
    func accessibilityContent() -> (children: [Any], nodes: [StableID]) {
        if let cache = accessibilityModel.cache {
            return cache
        }
        let order = nodeReadingOrder
        var regionOf: [StableID: StableID] = [:]
        for region in accessibilityModel.regions {
            for id in region.nodeIDs where regionOf[id] == nil {
                regionOf[id] = region.id
            }
        }
        var members: [StableID: [FlowNodeView]] = [:]
        for id in order {
            if let region = regionOf[id], let view = nodeViews[id] {
                members[region, default: []].append(view)
            }
        }
        var children: [Any] = []
        var nodes: [StableID] = []
        var emitted = Set<StableID>()
        for id in order {
            guard let view = nodeViews[id] else { continue }
            guard let region = regionOf[id], let group = accessibilityModel.groups[region] else {
                view.setAccessibilityParent(self)
                children.append(view)
                nodes.append(id)
                continue
            }
            guard emitted.insert(region).inserted else { continue }
            let views = members[region] ?? []
            group.members = views
            for member in views {
                member.setAccessibilityParent(group)
            }
            children.append(group)
            nodes.append(contentsOf: views.map(\.stableID))
        }
        accessibilityModel.cache = (children, nodes)
        return (children, nodes)
    }

    /// The rotors that have something to find: the delta states on a delta graph, and Untested while some node is
    /// badged untested.
    var offeredRotors: [FlowGraphRotor] {
        let decorations = activeNodeIDs.compactMap { nodeDecorations[$0] }
        guard decorations.contains(where: { $0.state != nil }) else { return [] }
        let hasUntested = decorations.contains { FlowGraphRotor.untested.matches($0) }
        return FlowGraphRotor.allCases.filter { $0 != .untested || hasUntested }
    }

    /// The rotor element for `kind`, made once.
    func rotor(_ kind: FlowGraphRotor) -> NSAccessibilityCustomRotor {
        if let existing = accessibilityModel.rotors[kind] {
            return existing
        }
        let search = FlowGraphRotorSearch(kind: kind, graph: self)
        let made = NSAccessibilityCustomRotor(label: kind.label, itemSearchDelegate: search)
        accessibilityModel.searches.append(search)
        accessibilityModel.rotors[kind] = made
        return made
    }

    /// The rotor's result after (or before) `current` in reading order, wrapping around, among nodes whose label
    /// contains `filter`. Moving there selects the node as a click would and scrolls it into view. Nil when the rotor
    /// finds nothing.
    func moveToRotorResult(
        _ kind: FlowGraphRotor,
        from current: StableID?,
        forward: Bool,
        filter: String = ""
    ) -> FlowNodeView? {
        let order = accessibilityNodeOrder
        let results = order.indices.filter { index in
            let id = order[index]
            guard kind.matches(nodeDecorations[id]) else { return false }
            guard !filter.isEmpty else { return true }
            return nodeViews[id]?.accessibilityLabel()?.localizedCaseInsensitiveContains(filter) == true
        }
        guard let first = results.first, let last = results.last else { return nil }
        let position = current.flatMap { order.firstIndex(of: $0) }
        let index: Int = if let position {
            forward ? results.first { $0 > position } ?? first : results.last { $0 < position } ?? last
        } else {
            forward ? first : last
        }
        let target = order[index]
        if target != currentSelection {
            choose(target)
        }
        scrollNode(withStableIDToVisible: target.rawValue)
        return nodeViews[target]
    }

    private var currentSelection: StableID? {
        selectedStableID.map(StableID.init(rawValue:))
    }
}

public extension FlowGraphView {
    override func accessibilityChildren() -> [Any]? {
        accessibilityContent().children
    }

    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? {
        accessibilityContent().children.compactMap { $0 as? any NSAccessibilityElementProtocol }
    }

    override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
        offeredRotors.map(rotor)
    }
}

/// A region of the graph as assistive apps read it: a group of its nodes in reading order, named by its construct and
/// changes. Its frame is asked of the graph each time, so it follows scrolling and zooming. Assistive apps ask on the
/// main thread.
final class FlowGraphRegionGroup: NSAccessibilityElement {
    let regionID: StableID
    private weak var graph: FlowGraphView?
    /// The region's node views, in reading order.
    var members: [FlowNodeView] = []

    @MainActor
    init(regionID: StableID, graph: FlowGraphView) {
        self.regionID = regionID
        self.graph = graph
        super.init()
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("FlowDelta.Review.GraphRegion.\(regionID.rawValue)")
        setAccessibilityParent(graph)
    }

    /// A group's label: its construct, its size and how many of its nodes changed, such as
    /// "for loop, 6 nodes, 2 changed".
    static func label(construct: String, nodeCount: Int, changedCount: Int, affectedCount: Int) -> String {
        var parts = [construct, nodeCount == 1 ? "1 node" : "\(nodeCount) nodes"]
        if changedCount > 0 {
            parts.append("\(changedCount) changed")
        }
        if affectedCount > 0 {
            parts.append("\(affectedCount) affected")
        }
        if changedCount == 0, affectedCount == 0 {
            parts.append("unchanged")
        }
        return parts.joined(separator: ", ")
    }

    override func accessibilityChildren() -> [Any]? {
        members
    }

    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? {
        members
    }

    override func accessibilityFrameInParentSpace() -> NSRect {
        let members = members
        return MainActor.assumeIsolated { Self.bounds(of: members) }
    }

    override func accessibilityFrame() -> NSRect {
        let (members, graph) = (members, graph)
        return MainActor.assumeIsolated {
            guard let graph else { return .zero }
            return NSAccessibility.screenRect(fromView: graph, rect: Self.bounds(of: members))
        }
    }

    /// The union of the members' frames in the graph.
    @MainActor
    private static func bounds(of members: [FlowNodeView]) -> NSRect {
        guard let first = members.first else { return .zero }
        return members.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }
}

/// Finds a rotor's results for assistive apps, which ask on the main thread.
final class FlowGraphRotorSearch: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
    let kind: FlowGraphRotor
    private weak var graph: FlowGraphView?

    @MainActor
    init(kind: FlowGraphRotor, graph: FlowGraphView) {
        self.kind = kind
        self.graph = graph
    }

    func rotor(
        _: NSAccessibilityCustomRotor,
        resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters
    ) -> NSAccessibilityCustomRotor.ItemResult? {
        let current = (searchParameters.currentItem?.targetElement as? FlowNodeView)?.stableID
        let forward = searchParameters.searchDirection != .previous
        let filter = searchParameters.filterString
        let (graph, kind) = (graph, kind)
        let target = MainActor.assumeIsolated {
            graph?.moveToRotorResult(kind, from: current, forward: forward, filter: filter)
        }
        return target.map(NSAccessibilityCustomRotor.ItemResult.init(targetElement:))
    }
}
