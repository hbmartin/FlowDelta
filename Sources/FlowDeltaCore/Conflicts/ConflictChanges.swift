/// One statement-level change a branch makes to a function the base has: a modified or removed statement, or a
/// block of statements added at one place.
struct ConflictUnit {
    enum Kind {
        case modified
        case removed
        case added
    }

    /// Unique within the branch.
    let key: String
    let kind: Kind
    /// The changed base node, or for added code the base node it follows.
    let baseNodeID: StableID
    /// For added code, the base node it follows and the edge it is added on; equal anchors are the same place.
    let anchorKey: String?
    /// The statement as the base reads it, or for added code its first new statement.
    let label: String
    let location: FlowConflictLocation
    /// The base lines the change touches. Added code touches the lines on either side of the place it is added in
    /// the text: see `ConflictInsertionPlaces`.
    let lines: ClosedRange<Int>?
    /// The delta nodes: one for a modified or removed statement, every added node of a block, in source order.
    let nodes: [FlowNodeDelta]
    /// Whether every node of the change is noise, so it changes no behavior.
    let isNoise: Bool

    var isInsertion: Bool {
        kind == .added
    }
}

/// The changes one branch makes to one function, as change units on base coordinates.
struct ConflictFunctionChanges {
    let function: FunctionFlowDelta
    /// The units sorted by key.
    let units: [ConflictUnit]
    /// Each new node's base counterpart, for nodes the branch kept.
    let baseIDByNewID: [StableID: StableID]
    /// The unit key of each changed delta node.
    let unitKeyByNodeID: [StableID: String]
    private let unitsByKey: [String: ConflictUnit]

    /// The units that change behavior.
    var behavioral: [ConflictUnit] {
        units.filter { !$0.isNoise }
    }

    func unit(containing nodeID: StableID) -> ConflictUnit? {
        unitKeyByNodeID[nodeID].flatMap { unitsByKey[$0] }
    }

    init(_ function: FunctionFlowDelta) {
        self.function = function
        var baseIDByNewID: [StableID: StableID] = [:]
        for node in function.nodes {
            if let old = node.old, let new = node.new {
                baseIDByNewID[new.id] = old.id
            }
        }
        self.baseIDByNewID = baseIDByNewID
        let basePath = function.entityChange.old?.path ?? function.path
        var units: [ConflictUnit] = []
        for node in function.nodes where node.state == .modified || node.state == .removed {
            guard let old = node.old, !old.isStructural, node.new?.isStructural != true else { continue }
            let removed = node.state == .removed
            let shown = removed ? old : node.new ?? old
            units.append(ConflictUnit(
                key: "\(function.id.rawValue)/\(node.id.rawValue)",
                kind: removed ? .removed : .modified,
                baseNodeID: old.id,
                anchorKey: nil,
                label: old.label,
                location: FlowConflictLocation(
                    path: removed ? basePath : function.path,
                    range: Self.span(shown.sourceRanges),
                    label: shown.label,
                    state: node.state
                ),
                lines: Self.lines(of: old.sourceRanges),
                nodes: [node],
                isNoise: node.noise != nil
            ))
        }
        if let newGraph = function.newGraph {
            units += Self.addedUnits(function, newGraph: newGraph, baseIDByNewID: baseIDByNewID)
        }
        self.units = units.sorted { $0.key < $1.key }
        unitsByKey = Dictionary(units.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var unitKeyByNodeID: [StableID: String] = [:]
        for unit in units {
            for node in unit.nodes {
                unitKeyByNodeID[node.id] = unit.key
            }
        }
        self.unitKeyByNodeID = unitKeyByNodeID
    }

    // MARK: Added code

    /// Groups added statements by the place they are added: the nearest kept node before them in the new graph and
    /// the edge leaving it, or, for code no kept node runs into, such as code after a `return`, the nearest kept node
    /// before it in source order.
    private static func addedUnits(
        _ function: FunctionFlowDelta,
        newGraph: ControlFlowGraph,
        baseIDByNewID: [StableID: StableID]
    ) -> [ConflictUnit] {
        let added = function.nodes.filter { $0.state == .added && $0.new?.isStructural == false }
        guard !added.isEmpty else { return [] }
        let index = FlowGraphIndex(newGraph)
        var anchors = anchors(index, baseIDByNewID: baseIDByNewID)
        let unanchored = added.compactMap(\.new).filter { anchors[$0.id] == nil }
        anchors.merge(sourceOrderAnchors(unanchored, index: index, baseIDByNewID: baseIDByNewID)) { graph, _ in graph }
        let places = ConflictInsertionPlaces(function, baseIDByNewID: baseIDByNewID)
        var baseLines: [StableID: ClosedRange<Int>] = [:]
        for node in function.oldGraph?.nodes ?? [] {
            baseLines[node.id] = lines(of: node.sourceRanges)
        }
        var groups: [String: (anchor: Anchor, nodes: [FlowNodeDelta])] = [:]
        for node in added {
            guard let new = node.new, let anchor = anchors[new.id] else { continue }
            groups[anchor.key, default: (anchor, [])].nodes.append(node)
        }
        return groups.keys.sorted().compactMap { key -> ConflictUnit? in
            guard let group = groups[key] else { return nil }
            let nodes = group.nodes.sorted { ($0.new?.sourceOrder ?? 0, $0.id) < ($1.new?.sourceOrder ?? 0, $1.id) }
            guard let first = nodes.first, let new = first.new else { return nil }
            // Added code without a range stands right after the statement it is anchored at.
            var lines = span(new.sourceRanges).flatMap(places.lines(at:))
            if lines == nil, let anchorLines = baseLines[group.anchor.baseID] {
                lines = anchorLines.upperBound ... (anchorLines.upperBound + 1)
            }
            return ConflictUnit(
                key: "\(function.id.rawValue)/added/\(key)",
                kind: .added,
                baseNodeID: group.anchor.baseID,
                anchorKey: key,
                label: new.label,
                location: FlowConflictLocation(
                    path: function.path,
                    range: span(new.sourceRanges),
                    label: new.label,
                    state: .added
                ),
                lines: lines,
                nodes: nodes,
                isNoise: nodes.allSatisfy { $0.noise != nil }
            )
        }
    }

    private struct Anchor {
        let baseID: StableID
        let key: String
    }

    /// The anchor of every added node the kept nodes reach: a breadth-first search from all kept nodes at once, so
    /// each added node takes the nearest. Kept nodes start in reverse source order, so of two equally near nodes the
    /// later statement wins.
    private static func anchors(
        _ index: FlowGraphIndex,
        baseIDByNewID: [StableID: StableID]
    ) -> [StableID: Anchor] {
        let sources = index.nodes.filter { baseIDByNewID[$0.id] != nil }
            .sorted { ($1.sourceOrder, $0.id) < ($0.sourceOrder, $1.id) }
        var anchors: [StableID: Anchor] = [:]
        var frontier: [StableID] = []
        for source in sources {
            guard let baseID = baseIDByNewID[source.id] else { continue }
            for edge in index.outgoing(from: source.id)
                where baseIDByNewID[edge.target] == nil && anchors[edge.target] == nil
            {
                let key = [baseID.rawValue, edge.kind.rawValue, edge.label ?? ""].joined(separator: "|")
                anchors[edge.target] = Anchor(baseID: baseID, key: key)
                frontier.append(edge.target)
            }
        }
        while !frontier.isEmpty {
            var next: [StableID] = []
            for id in frontier {
                guard let anchor = anchors[id] else { continue }
                for successor in index.successors(of: id)
                    where baseIDByNewID[successor] == nil && anchors[successor] == nil
                {
                    anchors[successor] = anchor
                    next.append(successor)
                }
            }
            frontier = next
        }
        return anchors
    }

    /// Anchors for added nodes no kept node runs into, such as code after a `return`, a `defer` the graph leaves
    /// unconnected, or blocks only such code reaches: the last kept node at or before each in source order, or the
    /// first kept node when none comes before. Exits are left out, since code never follows them.
    private static func sourceOrderAnchors(
        _ nodes: [FlowNode],
        index: FlowGraphIndex,
        baseIDByNewID: [StableID: StableID]
    ) -> [StableID: Anchor] {
        let kept = index.nodes.filter { baseIDByNewID[$0.id] != nil && $0.kind != .exit && $0.kind != .errorExit }
            .sorted { ($0.sourceOrder, $0.id) < ($1.sourceOrder, $1.id) }
        guard let firstKept = kept.first else { return [:] }
        var anchors: [StableID: Anchor] = [:]
        for node in nodes {
            var low = 0
            var high = kept.count
            while low < high {
                let middle = (low + high) / 2
                if kept[middle].sourceOrder <= node.sourceOrder {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            let anchorNode = low > 0 ? kept[low - 1] : firstKept
            guard let baseID = baseIDByNewID[anchorNode.id] else { continue }
            anchors[node.id] = Anchor(baseID: baseID, key: "\(baseID.rawValue)|sourceOrder|")
        }
        return anchors
    }

    // MARK: Ranges

    /// The range from the earliest start to the latest end of `ranges`, or nil for none.
    static func span(_ ranges: [SourceRange]) -> SourceRange? {
        guard let start = ranges.map(\.start).min(), let end = ranges.map(\.end).max() else { return nil }
        return SourceRange(start: start, end: max(start, end))
    }

    /// The lines from the first range's start to the last range's end, or nil for none.
    static func lines(of ranges: [SourceRange]) -> ClosedRange<Int>? {
        guard let span = span(ranges) else { return nil }
        return span.start.line ... max(span.start.line, span.end.line)
    }
}
