/// A region of unchanged control flow folded into one summary node.
public struct FlowCollapsedRegion: Hashable, Sendable, Identifiable {
    /// The summary node's ID. It derives from the region's ID only, so it is the same on every render.
    public let id: StableID
    public let regionID: StableID
    public let kind: FlowRegionKind
    /// The construct the region was lowered from, such as "for loop" or "if statement".
    public let construct: String
    /// The summary node's label, such as "for …". The node draws its count as a caption.
    public let label: String
    /// The delta node the region is entered through.
    public let entryID: StableID
    /// The delta nodes the summary stands for, sorted.
    public let nodeIDs: [StableID]

    public var nodeCount: Int {
        nodeIDs.count
    }

    /// What the summary adds to a node's decoration: its node count and its construct.
    public var decoration: FlowNodeDecoration {
        FlowNodeDecoration(state: .retained, summaryCount: nodeCount, summaryConstruct: construct)
    }

    /// How assistive technologies read the summary, such as "Collapsed: for loop, 7 unchanged nodes".
    public var accessibilityLabel: String {
        decoration.accessibilityLabel(for: label)
    }
}

/// Folds every maximal region of unchanged control flow in a function delta into one summary node, so a long function
/// shows only what changed and its context.
///
/// **Regions.** The target graph's recorded regions (the source graph's for a removed function), or the hammocks
/// `FlowRegionAnalysis` recovers for a report from before 0.4, mapped into delta node IDs by
/// ``regions(of:)``. A region whose nodes the delta does not all have is ignored.
///
/// **What collapses.** A region collapses when it has at least ``minimumNodeCount`` nodes; every node is retained,
/// noise-free and unprotected; none is the entry, the exit or the error exit; every edge between two of its nodes is
/// retained; the reviewer has not expanded it; and it holds no other region that is expanded or kept. Of those,
/// larger regions are taken first (ties by region ID) and a region overlapping one already taken is skipped, so only
/// maximal regions collapse and nested ones disappear with them. Expanding a region lets the regions inside it
/// collapse on their own and keeps every region around it open. Keeping a region, such as a selected summary's, keeps
/// every region around it open while it may still collapse itself.
///
/// **The result.** ``function`` is the delta with each collapsed region's nodes replaced by one retained summary
/// node, whose label names the construct (the node draws the count), whose source range spans its nodes' ranges on
/// each side, and whose source order is the earliest of theirs. Edges with an end inside a summary are rerouted to
/// it; edges inside one disappear. Rerouted edges between the same two drawn nodes merge into one, control and data
/// apart: its kind, label and state are the members' when they agree, otherwise `fallthrough`, none and `modified`;
/// a merged data edge names every symbol, sorted. Merged edges take IDs derived from their two ends. The result is
/// for display:
/// its base and target graphs are the original ones. Everything is sorted with total orders, so the output does not
/// depend on input order. With recorded regions the work is linear in the size of the function and its regions;
/// recovering hammocks for an older report costs what `FlowGraphAnalysis` does.
public struct FlowGraphCollapse: Sendable {
    /// The fewest nodes a region needs before it collapses.
    public static let minimumNodeCount = 3

    /// The function as analyzed, before collapsing.
    public let source: FunctionFlowDelta
    /// The candidate regions, in delta node IDs, sorted by ID.
    public let regions: [FlowRegion]
    /// Nodes whose regions never collapse, such as the selection.
    public let protectedNodeIDs: Set<StableID>
    /// Regions whose summaries stay drawn, such as a selected summary's: no region around one of them collapses.
    public let keptRegionIDs: Set<StableID>
    /// Regions the reviewer expanded, which stay open.
    public let expandedRegionIDs: Set<StableID>
    /// The regions folded into summaries, sorted by region ID.
    public let collapsedRegions: [FlowCollapsedRegion]
    /// The function with each collapsed region replaced by its summary node.
    public let function: FunctionFlowDelta
    private let summaryByNodeID: [StableID: Int]

    /// The IDs of the collapsed regions, sorted.
    public var collapsedRegionIDs: [StableID] {
        collapsedRegions.map(\.regionID)
    }

    /// Collapses `function`. `regions` are in delta node IDs and default to ``regions(of:)``.
    public init(
        _ function: FunctionFlowDelta,
        protecting protectedNodeIDs: Set<StableID> = [],
        keeping keptRegionIDs: Set<StableID> = [],
        expandedRegionIDs: Set<StableID> = [],
        regions: [FlowRegion]? = nil
    ) {
        let sortedRegions = (regions ?? Self.regions(of: function)).sorted { $0.id < $1.id }
        let index = CollapseNodeIndex(function)
        let chosen = Self.chooseRegions(
            sortedRegions,
            in: index,
            protecting: protectedNodeIDs,
            holdingOpen: (expanded: expandedRegionIDs, kept: keptRegionIDs)
        )
        var owner = [Int](repeating: -1, count: index.nodes.count)
        var hiddenBy: [StableID: Int] = [:]
        var collapsed: [FlowCollapsedRegion] = []
        for (summary, choice) in chosen.enumerated() {
            for position in choice.positions {
                owner[position] = summary
                hiddenBy[index.nodes[position].id] = summary
            }
            collapsed.append(Self.collapsedRegion(choice.region, positions: choice.positions, in: index))
        }
        source = function
        self.regions = sortedRegions
        self.protectedNodeIDs = protectedNodeIDs
        self.keptRegionIDs = keptRegionIDs
        self.expandedRegionIDs = expandedRegionIDs
        collapsedRegions = collapsed
        summaryByNodeID = hiddenBy
        self.function = chosen.isEmpty ? function : CollapseRewriter(
            index: index,
            owner: owner,
            summaries: collapsed,
            chosen: chosen.map(\.positions)
        ).rewrite(function)
    }

    /// The same collapse with `regionID` kept open, so the regions inside it may collapse instead.
    public func expanding(regionID: StableID) -> FlowGraphCollapse {
        FlowGraphCollapse(
            source,
            protecting: protectedNodeIDs,
            keeping: keptRegionIDs,
            expandedRegionIDs: expandedRegionIDs.union([regionID]),
            regions: regions
        )
    }

    /// The collapsed region a summary node stands for.
    public func collapsedRegion(withSummaryID id: StableID) -> FlowCollapsedRegion? {
        collapsedRegions.first { $0.id == id }
    }

    /// The collapsed region that hides a delta node, if one does.
    public func collapsedRegion(containing nodeID: StableID) -> FlowCollapsedRegion? {
        summaryByNodeID[nodeID].map { collapsedRegions[$0] }
    }

    /// The ID of the summary node for a region: the same for every render of that region.
    public static func summaryID(forRegion regionID: StableID) -> StableID {
        StableID(namespace: "flow-collapse-summary", components: [regionID.rawValue])
    }

    /// The function's regions in delta node IDs, sorted by ID: those recorded on the target graph (the base graph
    /// for a removed function), or the hammocks `FlowGraphAnalysis` recovers when the graph recorded none. Regions
    /// with a node the delta does not have are left out; continuations and early exits the delta does not have are
    /// dropped.
    public static func regions(of function: FunctionFlowDelta) -> [FlowRegion] {
        let usesTarget = function.newGraph != nil
        guard let graph = function.newGraph ?? function.oldGraph else { return [] }
        let recorded = graph.regions ?? FlowGraphAnalysis(graph).regions
        var nodeMapping: [StableID: StableID] = [:]
        for node in function.nodes {
            if let side = usesTarget ? node.new : node.old {
                nodeMapping[side.id] = node.id
            }
        }
        var edgeMapping: [StableID: StableID] = [:]
        for edge in function.edges {
            if let side = usesTarget ? edge.new : edge.old {
                edgeMapping[side.id] = edge.id
            }
        }
        return recorded.compactMap { region -> FlowRegion? in
            guard let entry = nodeMapping[region.entryID] else { return nil }
            var nodeIDs: [StableID] = []
            nodeIDs.reserveCapacity(region.nodeIDs.count)
            for id in region.nodeIDs {
                guard let mapped = nodeMapping[id] else { return nil }
                nodeIDs.append(mapped)
            }
            return FlowRegion(
                id: region.id,
                kind: region.kind,
                ownerSyntaxID: region.ownerSyntaxID,
                entryID: entry,
                nodeIDs: nodeIDs,
                parentID: region.parentID,
                continuationID: region.continuationID.flatMap { nodeMapping[$0] },
                earlyExitEdgeIDs: region.earlyExitEdgeIDs.compactMap { edgeMapping[$0] }
            )
        }.sorted { $0.id < $1.id }
    }

    // MARK: Choosing regions

    struct Choice {
        let region: FlowRegion
        /// The region's node positions in the index, ascending.
        let positions: [Int]
    }

    /// The regions that collapse, sorted by region ID.
    private static func chooseRegions(
        _ regions: [FlowRegion],
        in index: CollapseNodeIndex,
        protecting protected: Set<StableID>,
        holdingOpen openRegions: (expanded: Set<StableID>, kept: Set<StableID>)
    ) -> [Choice] {
        let expanded = openRegions.expanded
        let collapsible = index.nodes.indices.map { position in
            let node = index.nodes[position]
            return node.state == .retained && node.noise == nil && !protected.contains(node.id)
                && !index.boundaries.contains(position) && (node.new ?? node.old)?.isSynthetic == false
        }
        let changedSuccessors = index.changedSuccessors()
        // Folding a region around one the reviewer opened, or around a summary that stays drawn, would hide it.
        let heldRegions = regions.filter { expanded.contains($0.id) || openRegions.kept.contains($0.id) }
            .compactMap { region in index.positions(of: region).map { (id: region.id, positions: $0) } }
            .filter { !$0.positions.isEmpty }
        var stamp = [Int](repeating: -1, count: index.nodes.count)
        var candidates: [Choice] = []
        for (number, region) in regions.enumerated() where !expanded.contains(region.id) {
            guard region.nodeIDs.count >= minimumNodeCount else { continue }
            var positions: [Int] = []
            positions.reserveCapacity(region.nodeIDs.count)
            for id in region.nodeIDs {
                guard let position = index.position[id], collapsible[position] else { break }
                positions.append(position)
            }
            guard positions.count == region.nodeIDs.count else { continue }
            for position in positions {
                stamp[position] = number
            }
            let changesInside = positions.contains { position in
                changedSuccessors[position].contains { stamp[$0] == number }
            }
            let holdsAnother = heldRegions.contains { held in
                held.id != region.id && held.positions.allSatisfy { stamp[$0] == number }
            }
            if !changesInside, !holdsAnother {
                candidates.append(Choice(region: region, positions: positions.sorted()))
            }
        }
        candidates.sort { lhs, rhs in
            lhs.positions.count == rhs.positions.count
                ? lhs.region.id < rhs.region.id
                : lhs.positions.count > rhs.positions.count
        }
        var claimed = [Bool](repeating: false, count: index.nodes.count)
        var chosen: [Choice] = []
        for candidate in candidates where !candidate.positions.contains(where: { claimed[$0] }) {
            for position in candidate.positions {
                claimed[position] = true
            }
            chosen.append(candidate)
        }
        return chosen.sorted { $0.region.id < $1.region.id }
    }

    private static func collapsedRegion(
        _ region: FlowRegion,
        positions: [Int],
        in index: CollapseNodeIndex
    ) -> FlowCollapsedRegion {
        let entry = index.position[region.entryID].map { index.nodes[$0] }
        let entryLabel = (entry?.new ?? entry?.old)?.label
        let word = Self.keyword(kind: region.kind, entryLabel: entryLabel)
        return FlowCollapsedRegion(
            id: summaryID(forRegion: region.id),
            regionID: region.id,
            kind: region.kind,
            construct: construct(kind: region.kind, entryLabel: entryLabel),
            label: "\(word) \u{2026}",
            entryID: region.entryID,
            nodeIDs: positions.map { index.nodes[$0].id }.sorted()
        )
    }

    // MARK: Naming

    /// The keyword that names a region: the entry label's first word when it is one the region's kind is written
    /// with, such as `for` or `while` for a loop, otherwise the kind's own word.
    public static func keyword(kind: FlowRegionKind, entryLabel: String?) -> String {
        let vocabulary = Self.words(for: kind)
        let firstWord = entryLabel.map { label in String(label.prefix { $0.isLetter }).lowercased() }
        if let firstWord, vocabulary.written.contains(firstWord) {
            return firstWord
        }
        return vocabulary.fallback
    }

    /// The keywords a kind of region is written with, and the word for it when its entry starts with none of them.
    private static func words(for kind: FlowRegionKind) -> (written: [String], fallback: String) {
        switch kind {
        case .loop: (["for", "while", "repeat", "do"], "loop")
        case .if: (["if"], "if")
        case .guard: (["guard"], "guard")
        case .switch: (["switch", "select", "match"], "switch")
        case .try: (["try"], "try")
        case .do: (["do"], "do")
        case .other: ([], "block")
        }
    }

    /// The construct a region was lowered from, as a reader would name it: "for loop", "if statement", "do block".
    public static func construct(kind: FlowRegionKind, entryLabel: String?) -> String {
        let word = Self.keyword(kind: kind, entryLabel: entryLabel)
        return switch kind {
        case .loop: switch word {
            case "loop": "loop"
            case "repeat", "do": "\(word)-while loop"
            default: "\(word) loop"
            }
        case .if, .guard, .switch: "\(word) statement"
        case .try, .do: "\(word) block"
        case .other: "block"
        }
    }
}

/// The delta nodes of a function by position, with the maps from base and target node IDs.
struct CollapseNodeIndex {
    let nodes: [FlowNodeDelta]
    let position: [StableID: Int]
    let oldPosition: [StableID: Int]
    let newPosition: [StableID: Int]
    /// The positions of the entry, the exit and the error exit.
    let boundaries: Set<Int>
    private let function: FunctionFlowDelta

    init(_ function: FunctionFlowDelta) {
        self.function = function
        nodes = function.nodes
        var position: [StableID: Int] = [:]
        var oldPosition: [StableID: Int] = [:]
        var newPosition: [StableID: Int] = [:]
        for (index, node) in function.nodes.enumerated() {
            position[node.id] = index
            if let old = node.old {
                oldPosition[old.id] = index
            }
            if let new = node.new {
                newPosition[new.id] = index
            }
        }
        self.position = position
        self.oldPosition = oldPosition
        self.newPosition = newPosition
        let new = function.newGraph.map { [$0.entryID, $0.exitID, $0.errorExitID].compactMap { newPosition[$0] } }
        let old = function.oldGraph.map { [$0.entryID, $0.exitID, $0.errorExitID].compactMap { oldPosition[$0] } }
        boundaries = Set((new ?? []) + (old ?? []))
    }

    /// The positions of a region's nodes, or nil when the delta lacks one of them.
    func positions(of region: FlowRegion) -> [Int]? {
        let found = region.nodeIDs.compactMap { position[$0] }
        return found.count == region.nodeIDs.count ? found : nil
    }

    /// The positions an edge joins, through the side it is drawn from, or nil when the delta lacks an end.
    func ends(source: StableID, target: StableID, onTarget: Bool) -> (source: Int, target: Int)? {
        let mapping = onTarget ? newPosition : oldPosition
        guard let from = mapping[source], let to = mapping[target] else { return nil }
        return (from, to)
    }

    /// For each node, the targets of its changed control and data edges.
    func changedSuccessors() -> [[Int]] {
        var successors = [[Int]](repeating: [], count: nodes.count)
        for delta in function.edges where delta.state != .retained {
            guard let edge = delta.new ?? delta.old,
                  let joined = self.ends(source: edge.source, target: edge.target, onTarget: delta.new != nil)
            else { continue }
            successors[joined.source].append(joined.target)
        }
        for delta in function.dataFlow?.edges ?? [] where delta.state != .retained {
            guard let edge = delta.new ?? delta.old,
                  let joined = self.ends(source: edge.definition, target: edge.use, onTarget: delta.new != nil)
            else { continue }
            successors[joined.source].append(joined.target)
        }
        return successors
    }
}
