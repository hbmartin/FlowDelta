import FlowDeltaCore

/// The graph analyses one function delta reads, built once for each side that has a graph.
struct DeltaGraphAnalyses {
    let old: FlowGraphAnalysis?
    let new: FlowGraphAnalysis?

    init(oldGraph: ControlFlowGraph?, newGraph: ControlFlowGraph?) {
        old = oldGraph.map { FlowGraphAnalysis($0) }
        new = newGraph.map { FlowGraphAnalysis($0) }
    }

    /// The old graph's recorded regions, or the hammocks recovered from it when it recorded none. Recovery is
    /// computed on each access, so read this once.
    var oldRegions: [FlowRegion] {
        old?.regions ?? []
    }

    /// The new graph's recorded regions, or the hammocks recovered from it when it recorded none. Recovery is
    /// computed on each access, so read this once.
    var newRegions: [FlowRegion] {
        new?.regions ?? []
    }
}

/// Which retained statements a change of control affects, and why.
///
/// A *trigger* is a decision (a condition, a loop header, a `case`, a `catch` clause or a catch dispatch) that is
/// added, removed, or modified without noise. A retained statement that is not structural is affected:
///
/// - **R1, control dependence:** when its new node is transitively control dependent on a trigger's new node in the
///   new graph, or its old node on a trigger's old node in the old graph. A `case` or `catch` clause decides through
///   the edge that enters it, so its trigger reaches what depends on that edge. Implicit `try` edges are not
///   branches (see `FlowGraphAnalysis`), so statements after a `try` and the handlers it may reach depend on nothing
///   through them. The node links to its nearest triggers: those it depends on through no other trigger, so a
///   statement deep in a function is not linked to every changed guard above it.
/// - **R2, control context:** otherwise, when the decisions it directly depends on differ between the graphs: each
///   controller maps to its node delta, with the branch it decides through (the edge kind, or the entered node's
///   delta for a `case` or `catch` edge). A controller gained or lost on one branch changes because of what its
///   other branches do, so the triggers are the changed statements that depend on a differing controller through
///   its other branches, preferring the ones that jump (a return, break, continue or throw), or the controllers
///   themselves when no changed statement does.
///
/// Statements that run after a changed decision either way post-dominate it, so neither rule affects them; entries,
/// exits and synthesized nodes are never affected. Every walk is over positions, so the pass is linear in the graph
/// for each trigger and each differing controller.
struct ControlCausality {
    private let drafts: [NodeDraft]
    private let sides: [CausalitySide]

    init(drafts: [NodeDraft], analyses: DeltaGraphAnalyses) {
        self.drafts = drafts
        var indexByOld: [StableID: Int] = [:]
        var indexByNew: [StableID: Int] = [:]
        for (index, draft) in drafts.enumerated() {
            if let old = draft.old {
                indexByOld[old.id] = indexByOld[old.id] ?? index
            }
            if let new = draft.new {
                indexByNew[new.id] = indexByNew[new.id] ?? index
            }
        }
        sides = [
            analyses.old.map { CausalitySide(isNew: false, analysis: $0, draftIndex: indexByOld) },
            analyses.new.map { CausalitySide(isNew: true, analysis: $0, draftIndex: indexByNew) }
        ].compactMap(\.self)
    }

    /// The control links of each affected draft, by draft index; R1 links come before R2 links, and links are
    /// ordered by trigger ID.
    func links() -> [Int: [CausalityLink]] {
        guard drafts.contains(where: isEligible) else { return [:] }
        var result: [Int: [CausalityLink]] = [:]
        for (index, triggers) in dependenceTriggers() {
            result[index] = triggers.map { trigger in
                CausalityLink(
                    triggerID: drafts[trigger].id,
                    affectedID: drafts[index].id,
                    basis: .control,
                    explanation: dependenceExplanation(trigger: drafts[trigger]),
                    mechanism: .controlDependence
                )
            }
        }
        var causes = CauseCache(sides: sides)
        for index in drafts.indices where result[index] == nil && isEligible(drafts[index]) {
            guard let context = contextChange(of: index, causes: &causes) else { continue }
            result[index] = context.triggers.map { trigger in
                CausalityLink(
                    triggerID: drafts[trigger].id,
                    affectedID: drafts[index].id,
                    basis: .control,
                    explanation: context.explanation,
                    mechanism: .controlContext
                )
            }
        }
        return result
    }

    // MARK: R1

    /// The nearest triggers each draft depends on, sorted by trigger ID.
    private func dependenceTriggers() -> [Int: [Int]] {
        let isTrigger = drafts.map(Self.isTrigger)
        let triggers = drafts.indices.filter { isTrigger[$0] }
        guard !triggers.isEmpty else { return [:] }
        var found: [Int: Set<Int>] = [:]
        for side in sides {
            var walk = DependenceWalk(nodeCount: side.nodeCount)
            let isTriggerAt = side.draftAt.map { $0.map { isTrigger[$0] } ?? false }
            for trigger in triggers {
                guard let node = side.node(of: drafts[trigger]), let start = side.position(of: node.id) else {
                    continue
                }
                let seeds = side.dependents[start] + side.decisionEdgeDependents(of: node)
                let reached = walk.closure(from: seeds, dependents: side.dependents) { isTriggerAt[$0] && $0 != start }
                for position in reached {
                    guard let index = side.draftAt[position], index != trigger, isEligible(drafts[index]) else {
                        continue
                    }
                    found[index, default: []].insert(trigger)
                }
            }
        }
        return found.mapValues { $0.sorted { drafts[$0].id < drafts[$1].id } }
    }

    private func dependenceExplanation(trigger: NodeDraft) -> String {
        if let new = trigger.new {
            return "Control context changed: runs under \(new.label)."
        }
        return "Control context changed: no longer runs under \(trigger.old?.label ?? "a condition")."
    }

    // MARK: R2

    private struct ContextChange {
        let triggers: [Int]
        let explanation: String
    }

    /// How a retained draft's direct controllers changed, or nil when they did not.
    private func contextChange(of index: Int, causes: inout CauseCache) -> ContextChange? {
        let draft = drafts[index]
        guard let old = draft.old, let new = draft.new, sides.count == 2 else { return nil }
        let before = controllerKeys(of: old, side: sides[0])
        let after = controllerKeys(of: new, side: sides[1])
        guard before != after else { return nil }
        let gained = sortedKeys(after.subtracting(before))
        let lost = sortedKeys(before.subtracting(after))
        var triggers: Set<Int> = []
        var jumps: Set<Int> = []
        for key in gained + lost {
            for (sideIndex, side) in sides.enumerated() {
                guard let node = side.node(of: drafts[key.controller]), let start = side.position(of: node.id) else {
                    continue
                }
                let cause = CauseKey(side: sideIndex, position: start, branch: key.branch)
                let changed = changedDependents(of: cause, side: side, cache: &causes)
                triggers.formUnion(changed.map(\.draft))
                jumps.formUnion(changed.filter(\.jumps).map(\.draft))
            }
        }
        let chosen = jumps.isEmpty ? (triggers.isEmpty ? Set((gained + lost).map(\.controller)) : triggers) : jumps
        let explanation = if let first = gained.first {
            "Control context changed: now depends on \(label(of: first.controller))."
        } else {
            "Control context changed: no longer depends on \(lost.first.map { label(of: $0.controller) } ?? "")."
        }
        return ContextChange(triggers: chosen.sorted { drafts[$0].id < drafts[$1].id }, explanation: explanation)
    }

    /// A decision a node depends on: the controller's draft and the branch it decides through.
    private struct ControllerKey: Hashable {
        let controller: Int
        let branch: String
    }

    private func controllerKeys(of node: FlowNode, side: CausalitySide) -> Set<ControllerKey> {
        Set(side.analysis.controlDependence.controllers(of: node.id).compactMap { dependency in
            guard let position = side.position(of: dependency.controller), let controller = side.draftAt[position]
            else { return nil }
            return ControllerKey(controller: controller, branch: branch(of: dependency.edge, side: side))
        })
    }

    /// The branch an edge decides: its kind, and for a `case` or `catch` edge the node delta it enters.
    private func branch(of edge: FlowEdge, side: CausalitySide) -> String {
        switch edge.kind {
        case .switchCase, .catchFlow:
            let entered = side.position(of: edge.target).flatMap { side.draftAt[$0] }
            return "\(edge.kind.rawValue):\(entered.map { drafts[$0].id.rawValue } ?? edge.target.rawValue)"
        default:
            return edge.kind.rawValue
        }
    }

    private func sortedKeys(_ keys: Set<ControllerKey>) -> [ControllerKey] {
        keys.sorted { (drafts[$0.controller].id, $0.branch) < (drafts[$1.controller].id, $1.branch) }
    }

    /// The changed, non-noise statements that transitively depend on a controller through its branches other than
    /// the cause's.
    private func changedDependents(of cause: CauseKey, side: CausalitySide, cache: inout CauseCache)
        -> [ChangedDependent]
    {
        if let cached = cache.results[cause] {
            return cached
        }
        let id = side.analysis.index.nodeIDs[cause.position]
        let seeds = side.analysis.index.outgoing(from: id)
            .filter { branch(of: $0, side: side) != cause.branch }
            .flatMap { side.analysis.controlDependence.dependents(of: id, via: $0.id) }
            .compactMap { side.position(of: $0) }
        let reached = cache.walks[cause.side].closure(from: seeds, dependents: side.dependents) { _ in false }
        let result = reached.compactMap { position in
            side.draftAt[position].flatMap { index in
                Self.isChange(drafts[index]) ? ChangedDependent(draft: index, jumps: side.jumps(at: position)) : nil
            }
        }
        cache.results[cause] = result
        return result
    }

    private func label(of index: Int) -> String {
        drafts[index].new?.label ?? drafts[index].old?.label ?? "a decision"
    }

    // MARK: Predicates

    /// A retained statement: the only kind of draft control causality marks.
    private func isEligible(_ draft: NodeDraft) -> Bool {
        draft.state == .retained && draft.old?.isStructural != true && draft.new?.isStructural != true
    }

    /// Whether the draft is a decision that changed without noise.
    static func isTrigger(_ draft: NodeDraft) -> Bool {
        guard draft.noise == nil, draft.state == .added || draft.state == .removed || draft.state == .modified else {
            return false
        }
        return [draft.old, draft.new].contains { $0.map(isDecision) == true }
    }

    /// Whether the node decides where control goes: a condition or loop header, a `case`, a `catch` clause or the
    /// dispatch that chooses among `catch` clauses.
    static func isDecision(_ node: FlowNode) -> Bool {
        switch node.kind {
        case .condition, .switchCase, .catchBlock: true
        default: node.synthesis?.role == FlowNodeSynthesis.catchDispatch
        }
    }

    /// Whether the draft is a statement that was added, removed or modified without noise.
    private static func isChange(_ draft: NodeDraft) -> Bool {
        draft.noise == nil && draft.state != .retained && draft.state != .affected
            && draft.old?.isStructural != true && draft.new?.isStructural != true
    }
}

/// A changed statement that depends on a controller, and whether it jumps out of its sequence.
private struct ChangedDependent {
    let draft: Int
    let jumps: Bool
}

/// A controller on one side, with the branch whose change is being explained.
private struct CauseKey: Hashable {
    let side: Int
    let position: Int
    let branch: String
}

/// The changed dependents found for each cause, and a reusable walk for each side.
private struct CauseCache {
    var results: [CauseKey: [ChangedDependent]] = [:]
    var walks: [DependenceWalk]

    init(sides: [CausalitySide]) {
        walks = sides.map { DependenceWalk(nodeCount: $0.nodeCount) }
    }
}

/// A depth-first closure over control-dependence positions that reuses its visited marks between walks.
private struct DependenceWalk {
    private var mark: [Int]
    private var generation = 0

    init(nodeCount: Int) {
        mark = Array(repeating: 0, count: nodeCount)
    }

    /// Every position reachable from `seeds` through `dependents`, seeds included, in visiting order. A position
    /// where `stops` holds is visited but not walked through.
    mutating func closure(from seeds: [Int], dependents: [[Int]], stops: (Int) -> Bool) -> [Int] {
        generation += 1
        var result: [Int] = []
        var pending: [Int] = []
        for seed in seeds where mark[seed] != generation {
            mark[seed] = generation
            pending.append(seed)
        }
        while let current = pending.popLast() {
            result.append(current)
            guard !stops(current) else { continue }
            for next in dependents[current] where mark[next] != generation {
                mark[next] = generation
                pending.append(next)
            }
        }
        return result
    }
}

/// One graph's control dependence by position, with the draft each node belongs to.
private struct CausalitySide {
    static let jumpKinds: Set<FlowEdgeKind> = [.returnFlow, .breakFlow, .continueFlow, .throwFlow]

    let isNew: Bool
    let analysis: FlowGraphAnalysis
    /// The draft index of each node, by position in graph order.
    let draftAt: [Int?]
    /// The nodes that directly depend on each node, by position.
    let dependents: [[Int]]
    private let positions: [StableID: Int]

    init(isNew: Bool, analysis: FlowGraphAnalysis, draftIndex: [StableID: Int]) {
        self.isNew = isNew
        self.analysis = analysis
        let ids = analysis.index.nodeIDs
        var positions: [StableID: Int] = [:]
        positions.reserveCapacity(ids.count)
        for (position, id) in ids.enumerated() {
            positions[id] = position
        }
        self.positions = positions
        draftAt = ids.map { draftIndex[$0] }
        dependents = ids.map { id in
            analysis.controlDependence.dependents(of: id).compactMap { positions[$0] }
        }
    }

    var nodeCount: Int {
        draftAt.count
    }

    func position(of id: StableID) -> Int? {
        positions[id]
    }

    func node(of draft: NodeDraft) -> FlowNode? {
        isNew ? draft.new : draft.old
    }

    /// For a `case` or `catch` clause, the nodes that depend on the edges entering it from its dispatcher.
    func decisionEdgeDependents(of node: FlowNode) -> [Int] {
        guard node.kind == .switchCase || node.kind == .catchBlock else { return [] }
        return analysis.index.incoming(to: node.id)
            .filter { $0.kind == .switchCase || $0.kind == .catchFlow }
            .flatMap { analysis.controlDependence.dependents(of: $0.source, via: $0.id) }
            .compactMap { positions[$0] }
    }

    /// Whether the node at `position` leaves its sequence by a return, break, continue or throw.
    func jumps(at position: Int) -> Bool {
        analysis.index.outgoing(from: analysis.index.nodeIDs[position]).contains { Self.jumpKinds.contains($0.kind) }
    }
}
