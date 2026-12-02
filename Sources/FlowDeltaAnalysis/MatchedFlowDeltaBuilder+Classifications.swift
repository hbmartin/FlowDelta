import FlowDeltaCore

extension MatchedFlowDeltaBuilder {
    /// The kinds of control change a function delta makes. Nodes whose change is noise never count. A *decision* is
    /// what `ControlCausality.isDecision` accepts: a condition or loop header, a `case`, a `catch` clause or a catch
    /// dispatch.
    ///
    /// - `guardInserted`: an added condition labeled `guard …`.
    /// - `branchAdded` and `branchRemoved`: an added or removed condition or `case`.
    /// - `conditionChanged`: a modified decision, or an added and a removed decision in the same enclosing region:
    ///   the innermost region that contains the decision without being entered through it, matched across the
    ///   graphs through the node delta of its entry (or both at the top level).
    /// - `loopChanged`: a modified loop decision (a decision with a `loopBack` edge in or out), or an added or removed
    ///   `loopBack` edge with an endpoint that is not unchanged. A node is unchanged when it is retained, affected,
    ///   or modified only by noise.
    /// - `errorPathAdded`: an added `throwFlow` edge whose source node is added, or modified without noise. An edge
    ///   that only moved to a new target, such as a new `catch`, does not count.
    /// - `earlyReturnAdded`: an added `return` that skips statements: some region that contains it in the new graph,
    ///   innermost first, has a continuation from which a statement is reached through structural nodes only. A new
    ///   final `return`, or returns that end every branch of a statement the function ends with, are not early.
    func classifications(
        nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta],
        analyses: DeltaGraphAnalyses
    ) -> [FlowChangeClassification] {
        let lookup = DeltaNodeLookup(nodes)
        var result = nodeClassifications(nodes.filter { $0.noise == nil })
        if replacesDecision(nodes, lookup: lookup, analyses: analyses) {
            result.insert(.conditionChanged)
        }
        if changesLoop(nodes, edges: edges, lookup: lookup, analyses: analyses) {
            result.insert(.loopChanged)
        }
        if edges.contains(where: { isNewErrorPath($0, lookup: lookup) }) {
            result.insert(.errorPathAdded)
        }
        if addsEarlyReturn(nodes, analyses: analyses) {
            result.insert(.earlyReturnAdded)
        }
        return result.sorted { $0.rawValue < $1.rawValue }
    }

    private func nodeClassifications(_ nodes: [FlowNodeDelta]) -> Set<FlowChangeClassification> {
        var result: Set<FlowChangeClassification> = []
        for node in nodes {
            guard let value = node.new ?? node.old else { continue }
            let isBranch = value.kind == .condition || value.kind == .switchCase
            switch node.state {
            case .added where isBranch:
                result.insert(.branchAdded)
                if value.kind == .condition, value.label.hasPrefix("guard ") {
                    result.insert(.guardInserted)
                }
            case .removed where isBranch:
                result.insert(.branchRemoved)
            case .modified where ControlCausality.isDecision(value):
                result.insert(.conditionChanged)
            default:
                break
            }
        }
        return result
    }

    // MARK: Condition replaced

    /// Whether an added and a removed decision share their enclosing region.
    private func replacesDecision(
        _ nodes: [FlowNodeDelta],
        lookup: DeltaNodeLookup,
        analyses: DeltaGraphAnalyses
    ) -> Bool {
        let decisions = nodes.filter { node in
            node.noise == nil && (node.new ?? node.old).map(ControlCausality.isDecision) == true
        }
        let added = decisions.filter { $0.state == .added }.compactMap(\.new)
        let removed = decisions.filter { $0.state == .removed }.compactMap(\.old)
        guard !added.isEmpty, !removed.isEmpty else { return false }
        let newRegions = RegionNesting(analyses.newRegions)
        let oldRegions = RegionNesting(analyses.oldRegions)
        let addedKeys = Set(added.map { node in
            newRegions.enclosing(node.id).map { lookup.deltaID(new: $0.entryID) }
        })
        return removed.contains { node in
            addedKeys.contains(oldRegions.enclosing(node.id).map { lookup.deltaID(old: $0.entryID) })
        }
    }

    // MARK: Loops

    private func changesLoop(
        _ nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta],
        lookup: DeltaNodeLookup,
        analyses: DeltaGraphAnalyses
    ) -> Bool {
        let headerChanged = nodes.contains { node in
            guard node.state == .modified, node.noise == nil else { return false }
            return Self.isLoopDecision(node.new, in: analyses.new) || Self.isLoopDecision(node.old, in: analyses.old)
        }
        return headerChanged || edges.contains { edge in
            switch edge.state {
            case .added:
                guard let new = edge.new, new.kind == .loopBack else { return false }
                return !lookup.isUnchanged(new: new.source) || !lookup.isUnchanged(new: new.target)
            case .removed:
                guard let old = edge.old, old.kind == .loopBack else { return false }
                return !lookup.isUnchanged(old: old.source) || !lookup.isUnchanged(old: old.target)
            default:
                return false
            }
        }
    }

    /// Whether the node is a decision with a `loopBack` edge in or out: a loop's condition.
    private static func isLoopDecision(_ node: FlowNode?, in analysis: FlowGraphAnalysis?) -> Bool {
        guard let node, let analysis, ControlCausality.isDecision(node) else { return false }
        return analysis.index.incoming(to: node.id).contains { $0.kind == .loopBack }
            || analysis.index.outgoing(from: node.id).contains { $0.kind == .loopBack }
    }

    // MARK: Error paths

    private func isNewErrorPath(_ edge: FlowEdgeDelta, lookup: DeltaNodeLookup) -> Bool {
        guard edge.state == .added, let new = edge.new, new.kind == .throwFlow,
              let source = lookup.node(new: new.source)
        else { return false }
        return source.state == .added || (source.state == .modified && source.noise == nil)
    }

    // MARK: Early returns

    private func addsEarlyReturn(_ nodes: [FlowNodeDelta], analyses: DeltaGraphAnalyses) -> Bool {
        let returns = nodes.filter { $0.state == .added && $0.noise == nil }.compactMap(\.new).filter { node in
            !node.isStructural && Self.isReturn(node.label)
        }
        guard !returns.isEmpty, let analysis = analyses.new else { return false }
        let nesting = RegionNesting(analyses.newRegions)
        return returns.contains { node in
            var region = nesting.innermost(containing: node.id)
            while let current = region {
                if let continuation = current.continuationID, Self.reachesStatement(from: continuation, in: analysis) {
                    return true
                }
                region = nesting.parent(of: current)
            }
            return false
        }
    }

    /// Whether the label is a `return` statement's: `return` followed by nothing or by something other than a name.
    static func isReturn(_ label: String) -> Bool {
        startsWith("return", label)
    }

    /// Whether the label starts with the keyword: the keyword followed by nothing or by something other than a name.
    static func startsWith(_ keyword: String, _ label: String) -> Bool {
        guard label.hasPrefix(keyword) else { return false }
        guard let next = label.dropFirst(keyword.count).first else { return true }
        return !(next.isLetter || next.isNumber || next == "_")
    }

    /// Whether a statement is reached from `start` through structural nodes only (`start` included).
    private static func reachesStatement(from start: StableID, in analysis: FlowGraphAnalysis) -> Bool {
        var visited: Set<StableID> = [start]
        var pending = [start]
        while let current = pending.popLast() {
            guard let node = analysis.index.node(id: current) else { continue }
            if !node.isStructural {
                return true
            }
            for next in analysis.index.successors(of: current) where visited.insert(next).inserted {
                pending.append(next)
            }
        }
        return false
    }
}

/// The node deltas of a function by the IDs of their old and new nodes.
struct DeltaNodeLookup {
    private let nodes: [FlowNodeDelta]
    private let indexByOld: [StableID: Int]
    private let indexByNew: [StableID: Int]

    init(_ nodes: [FlowNodeDelta]) {
        self.nodes = nodes
        var indexByOld: [StableID: Int] = [:]
        var indexByNew: [StableID: Int] = [:]
        for (index, node) in nodes.enumerated() {
            if let old = node.old {
                indexByOld[old.id] = indexByOld[old.id] ?? index
            }
            if let new = node.new {
                indexByNew[new.id] = indexByNew[new.id] ?? index
            }
        }
        self.indexByOld = indexByOld
        self.indexByNew = indexByNew
    }

    func node(old id: StableID) -> FlowNodeDelta? {
        indexByOld[id].map { nodes[$0] }
    }

    func node(new id: StableID) -> FlowNodeDelta? {
        indexByNew[id].map { nodes[$0] }
    }

    /// The node delta's ID for an old node, or the node's own ID when no delta has it.
    func deltaID(old id: StableID) -> StableID {
        node(old: id)?.id ?? id
    }

    /// The node delta's ID for a new node, or the node's own ID when no delta has it.
    func deltaID(new id: StableID) -> StableID {
        node(new: id)?.id ?? id
    }

    func isUnchanged(old id: StableID) -> Bool {
        node(old: id).map(Self.isUnchanged) == true
    }

    func isUnchanged(new id: StableID) -> Bool {
        node(new: id).map(Self.isUnchanged) == true
    }

    /// Whether the node's own statement is the same: retained, affected, or modified only by noise.
    private static func isUnchanged(_ node: FlowNodeDelta) -> Bool {
        node.state == .retained || node.state == .affected || (node.state == .modified && node.noise != nil)
    }
}

/// How one graph's regions nest.
struct RegionNesting {
    private let byID: [StableID: FlowRegion]
    private let innermostByNode: [StableID: FlowRegion]

    init(_ regions: [FlowRegion]) {
        byID = Dictionary(regions.map { ($0.id, $0) }) { first, _ in first }
        var innermost: [StableID: FlowRegion] = [:]
        // Larger regions first, so each node ends with the smallest region that contains it.
        for region in regions.sorted(by: { ($1.nodeIDs.count, $0.id) < ($0.nodeIDs.count, $1.id) }) {
            for node in region.nodeIDs {
                innermost[node] = region
            }
        }
        innermostByNode = innermost
    }

    func innermost(containing id: StableID) -> FlowRegion? {
        innermostByNode[id]
    }

    func parent(of region: FlowRegion) -> FlowRegion? {
        region.parentID.flatMap { byID[$0] }
    }

    /// The innermost region that contains the node without being entered through it.
    func enclosing(_ id: StableID) -> FlowRegion? {
        var region = innermost(containing: id)
        while let current = region, current.entryID == id {
            region = parent(of: current)
        }
        return region
    }
}
