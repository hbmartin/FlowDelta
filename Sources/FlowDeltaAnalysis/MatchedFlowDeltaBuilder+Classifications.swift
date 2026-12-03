import FlowDeltaCore

extension MatchedFlowDeltaBuilder {
    /// The kinds of control change a function delta makes. Nodes whose change is noise never count. A *decision* is
    /// what `ControlCausality.isDecision` accepts: a condition or loop header, a `case`, a `catch` clause or a catch
    /// dispatch.
    ///
    /// - `guardInserted`: an added condition labeled `guard …`.
    /// - `branchAdded` and `branchRemoved`: an added or removed condition or `case`.
    /// - `conditionChanged`: a modified decision, or an added and a removed decision of the same kind (node kind and
    ///   leading keyword, such as `if` or `for`) at the same place: in the same enclosing region (the innermost
    ///   region that contains the decision without being entered through it, matched across the graphs through the
    ///   node delta of its entry, or both at the top level) and with a shared anchor (a predecessor, or the statement
    ///   its own region continues to, with the same node delta).
    /// - `loopChanged`: a loop decision that is added, removed, or modified without noise, or an added or removed
    ///   `loopBack` edge into a header that is not unchanged, or out of a loop decision that is not. A *loop
    ///   decision* is the entry of a recorded `loop` region or a loop header the graph's loop forest finds, when it is
    ///   a decision, or a decision whose back edge returns to a header that is not one, as a `repeat`-`while`
    ///   condition. A node is unchanged when it is retained, affected, or changed only by noise. A statement added at
    ///   the end of a loop body, which moves the body's back edge, is not a loop change.
    /// - `errorPathAdded`: an added `throwFlow` edge that a statement now throws through, directly or through the
    ///   `defer` or `finally` copies it runs on the way: the statement is added, or modified from one that could not
    ///   throw, without noise (so not by a rewrite, which may add or remove a statement). An edge that only moved, to
    ///   a new `catch` or through a new `defer`, does not count.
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
        if edges.contains(where: { isNewErrorPath($0, lookup: lookup, analyses: analyses) }) {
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

    /// Whether an added and a removed decision of the same kind sit at the same place.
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
        guard !added.isEmpty, !removed.isEmpty, let oldAnalysis = analyses.old, let newAnalysis = analyses.new else {
            return false
        }
        let newPlaces = DecisionPlaces(analysis: newAnalysis, regions: analyses.newRegions) { lookup.deltaID(new: $0) }
        let oldPlaces = DecisionPlaces(analysis: oldAnalysis, regions: analyses.oldRegions) { lookup.deltaID(old: $0) }
        let addedPlaces = added.map(newPlaces.place)
        return removed.contains { node in
            let place = oldPlaces.place(of: node)
            return addedPlaces.contains { $0.matches(place) }
        }
    }

    // MARK: Loops

    private func changesLoop(
        _ nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta],
        lookup: DeltaNodeLookup,
        analyses: DeltaGraphAnalyses
    ) -> Bool {
        let decisions = nodes.filter { node in
            node.noise == nil && node.state != .retained && node.state != .affected
                && (node.new ?? node.old).map(ControlCausality.isDecision) == true
        }
        let backEdges = edges.filter { edge in
            (edge.state == .added && edge.new?.kind == .loopBack) ||
                (edge.state == .removed && edge.old?.kind == .loopBack)
        }
        guard !decisions.isEmpty || !backEdges.isEmpty else { return false }
        let oldLoops = LoopDecisions(analysis: analyses.old, regions: analyses.oldRegions)
        let newLoops = LoopDecisions(analysis: analyses.new, regions: analyses.newRegions)
        let decisionChanged = decisions.contains { node in
            node.new.map(newLoops.contains) == true || node.old.map(oldLoops.contains) == true
        }
        return decisionChanged || backEdges.contains { edge in
            if let new = edge.new {
                return !lookup.isUnchanged(new: new.target)
                    || (newLoops.containsNode(id: new.source) && !lookup.isUnchanged(new: new.source))
            }
            guard let old = edge.old else { return false }
            return !lookup.isUnchanged(old: old.target)
                || (oldLoops.containsNode(id: old.source) && !lookup.isUnchanged(old: old.source))
        }
    }

    // MARK: Error paths

    private func isNewErrorPath(_ edge: FlowEdgeDelta, lookup: DeltaNodeLookup, analyses: DeltaGraphAnalyses) -> Bool {
        guard edge.state == .added, let new = edge.new, new.kind == .throwFlow, let analysis = analyses.new else {
            return false
        }
        return Self.throwingStatements(through: new.source, in: analysis).contains { id in
            guard let node = lookup.node(new: id), node.noise == nil else { return false }
            switch node.state {
            case .added:
                return true
            case .modified:
                guard let old = node.old, let oldAnalysis = analyses.old else { return true }
                return !Self.canThrow(from: old.id, in: oldAnalysis)
            case .removed, .retained, .affected:
                return false
            }
        }
    }

    /// The statements whose throws leave through `id`: the node itself when it is a statement, or the statements
    /// whose `defer` or `finally` copies lead to it.
    private static func throwingStatements(through id: StableID, in analysis: FlowGraphAnalysis) -> [StableID] {
        var result: [StableID] = []
        var visited: Set<StableID> = [id]
        var pending = [id]
        while let current = pending.popLast() {
            guard let node = analysis.index.node(id: current) else { continue }
            if !node.isStructural {
                result.append(current)
            } else if node.synthesis?.role == FlowNodeSynthesis.deferCopy {
                for source in analysis.index.predecessors(of: current) where visited.insert(source).inserted {
                    pending.append(source)
                }
            }
        }
        return result.sorted()
    }

    /// Whether the node has a `throwFlow` edge, directly or from the `defer` or `finally` copies it runs.
    private static func canThrow(from id: StableID, in analysis: FlowGraphAnalysis) -> Bool {
        var visited: Set<StableID> = [id]
        var pending = [id]
        while let current = pending.popLast() {
            for edge in analysis.index.outgoing(from: current) {
                if edge.kind == .throwFlow {
                    return true
                }
                if analysis.index.node(id: edge.target)?.synthesis?.role == FlowNodeSynthesis.deferCopy,
                   visited.insert(edge.target).inserted
                {
                    pending.append(edge.target)
                }
            }
        }
        return false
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

    /// Whether the node's own statement is the same: retained, affected, or changed only by noise. A statement a
    /// rewrite adds or removes counts, because it stands for an equivalent one on the other side, as when Swift's
    /// `x = x & m` becomes `x &= m` and the two do not pair.
    private static func isUnchanged(_ node: FlowNodeDelta) -> Bool {
        node.state == .retained || node.state == .affected || node.noise != nil
    }
}

/// How one graph's regions nest.
struct RegionNesting {
    private let byID: [StableID: FlowRegion]
    private let byEntry: [StableID: FlowRegion]
    private let innermostByNode: [StableID: FlowRegion]

    init(_ regions: [FlowRegion]) {
        byID = Dictionary(regions.map { ($0.id, $0) }) { first, _ in first }
        byEntry = Dictionary(regions.sorted { $0.id < $1.id }.map { ($0.entryID, $0) }) { first, _ in first }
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

    /// The region entered through the node, if any; the first by ID when several are.
    func entered(through id: StableID) -> FlowRegion? {
        byEntry[id]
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
