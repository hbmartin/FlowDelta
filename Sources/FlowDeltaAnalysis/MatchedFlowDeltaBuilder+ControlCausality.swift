import FlowDeltaCore

/// Which retained statements a change of control affects, and why.
///
/// Control dependence is read from `DeltaGraphAnalyses.oldDependence` and `newDependence`, where a catch dispatch
/// that does not catch every error also decides whether the error goes on. A *trigger* is a decision (a condition or
/// loop header, a `case`, a `catch` clause or a catch dispatch) that is added, removed, or modified without noise. A
/// retained statement that is not structural is affected:
///
/// - **R1, control dependence:** when its new node is transitively control dependent on a trigger's new node in the
///   new graph, or its old node on a trigger's old node in the old graph. A `case` or `catch` clause decides through
///   the edges of its dispatcher: the one into it, the ones into the clauses matched after it, and the ones no clause
///   takes (see `CausalitySide.clauseDependents`). Implicit `try` edges are not branches (see `FlowGraphAnalysis`),
///   so statements after a `try` depend on nothing through them. The node links to its nearest triggers: those it
///   depends on through no other trigger, so a statement deep in a function is not linked to every changed guard
///   above it. The explanation names the side it was reached on: "runs under" the new decision, or "no longer runs
///   under" the old one when only the old graph reaches it.
/// - **R2, control context:** otherwise, when the decisions it directly depends on differ between the graphs: each
///   controller maps to its node delta, with the arm it decides through. An arm is the edge into a `case` or `catch`
///   clause (or the `unmatched` edge), named by the clause's node delta; otherwise the true edge (the `loopBack` of a
///   `repeat`-`while` condition, which has none) or every other edge, whatever kind the builder gave it. A controller
///   gained or lost on one arm changes because of what its other arms do, so the triggers are the changed statements
///   that depend on a differing controller through its other arms, preferring the ones that jump (a return, break,
///   continue or throw; see `CausalitySide.jumps`), or the controllers themselves when no changed statement does.
///   The context reaches further down: a retained statement that transitively depends on an R2-affected decision,
///   through no trigger and no other R2-affected decision, is affected with that decision's triggers.
///
/// Statements that run after a changed decision either way post-dominate it, so neither rule affects them; entries,
/// exits and synthesized nodes are never affected. Every walk is over positions and every controller's dependents are
/// grouped by arm once, so the pass is linear in the graph for each trigger and each differing controller.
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
            analyses.oldDependence.map { CausalitySide(isNew: false, analysis: $0, draftIndex: indexByOld) },
            analyses.newDependence.map { CausalitySide(isNew: true, analysis: $0, draftIndex: indexByNew) }
        ].compactMap(\.self)
    }

    /// The control links of each affected draft, by draft index; each draft's links come from one rule and are
    /// ordered by trigger ID.
    func links() -> [Int: [CausalityLink]] {
        guard drafts.contains(where: isEligible) else { return [:] }
        let isTrigger = drafts.map(Self.isTrigger)
        var result: [Int: [CausalityLink]] = [:]
        for (index, triggers) in dependenceTriggers(isTrigger: isTrigger) {
            result[index] = triggers.map { trigger in
                link(trigger.index, index, dependenceExplanation(trigger), .controlDependence)
            }
        }
        var cache = CauseCache(sides: sides)
        var contexts: [Int: ContextChange] = [:]
        for index in drafts.indices where result[index] == nil && isEligible(drafts[index]) {
            contexts[index] = contextChange(of: index, cache: &cache)
        }
        let inherited = inheritedContexts(contexts, isTrigger: isTrigger, taken: Set(result.keys))
        for (index, context) in contexts.merging(inherited, uniquingKeysWith: { direct, _ in direct }) {
            result[index] = context.triggers.map { link($0, index, context.explanation, .controlContext) }
        }
        return result
    }

    private func link(_ trigger: Int, _ affected: Int, _ explanation: String, _ mechanism: CausalityMechanism)
        -> CausalityLink
    {
        CausalityLink(
            triggerID: drafts[trigger].id,
            affectedID: drafts[affected].id,
            basis: .control,
            explanation: explanation,
            mechanism: mechanism
        )
    }

    // MARK: R1

    private struct DependenceTrigger {
        let index: Int
        let reachedInNew: Bool
    }

    /// The nearest triggers each draft depends on, sorted by trigger ID.
    private func dependenceTriggers(isTrigger: [Bool]) -> [Int: [DependenceTrigger]] {
        let triggers = drafts.indices.filter { isTrigger[$0] }
        guard !triggers.isEmpty else { return [:] }
        var found: [Int: [Int: Bool]] = [:]
        for side in sides {
            var walk = DependenceWalk(nodeCount: side.nodeCount)
            let isTriggerAt = side.draftAt.map { $0.map { isTrigger[$0] } ?? false }
            for trigger in triggers {
                guard let node = side.node(of: drafts[trigger]), let start = side.position(of: node.id) else {
                    continue
                }
                let seeds = side.dependents[start] + side.clauseDependents(of: node)
                let reached = walk.closure(from: seeds, dependents: side.dependents) { isTriggerAt[$0] && $0 != start }
                for position in reached {
                    guard let index = side.draftAt[position], index != trigger, isEligible(drafts[index]) else {
                        continue
                    }
                    found[index, default: [:]][trigger] = found[index]?[trigger] == true || side.isNew
                }
            }
        }
        return found.mapValues { byTrigger in
            byTrigger.map { DependenceTrigger(index: $0.key, reachedInNew: $0.value) }
                .sorted { drafts[$0.index].id < drafts[$1.index].id }
        }
    }

    private func dependenceExplanation(_ trigger: DependenceTrigger) -> String {
        let draft = drafts[trigger.index]
        if trigger.reachedInNew, let new = draft.new {
            return "Control context changed: runs under \(new.label)."
        }
        return "Control context changed: no longer runs under \(draft.old?.label ?? draft.new?.label ?? "a decision")."
    }

    // MARK: R2

    private struct ContextChange {
        let triggers: [Int]
        let explanation: String
    }

    /// How a retained draft's direct controllers changed, or nil when they did not.
    private func contextChange(of index: Int, cache: inout CauseCache) -> ContextChange? {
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
                guard let node = side.node(of: drafts[key.controller]), let position = side.position(of: node.id)
                else { continue }
                for arm in arms(of: position, side: sideIndex, cache: &cache) where arm.branch != key.branch {
                    triggers.formUnion(arm.changed.map(\.draft))
                    jumps.formUnion(arm.changed.filter(\.jumps).map(\.draft))
                }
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

    /// A decision a node depends on: the controller's draft and the arm it decides through.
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

    /// The arm an edge decides: the clause it enters for a `case` or `catch` edge, else the true arm or the other.
    private func branch(of edge: FlowEdge, side: CausalitySide) -> String {
        switch edge.kind {
        case .switchCase, .catchFlow:
            let entered = side.position(of: edge.target).flatMap { side.draftAt[$0] }
            return "\(edge.kind.rawValue):\(entered.map { drafts[$0].id.rawValue } ?? edge.target.rawValue)"
        case .conditionTrue:
            return "true"
        case .loopBack where !side.hasTrueEdge(from: edge.source):
            return "true"
        default:
            return "other"
        }
    }

    private func sortedKeys(_ keys: Set<ControllerKey>) -> [ControllerKey] {
        keys.sorted { (drafts[$0.controller].id, $0.branch) < (drafts[$1.controller].id, $1.branch) }
    }

    /// The changed, non-noise statements that transitively depend on a controller through each of its arms; computed
    /// once per controller and side.
    private func arms(of position: Int, side sideIndex: Int, cache: inout CauseCache) -> [ArmChanges] {
        let key = SidePosition(side: sideIndex, position: position)
        if let cached = cache.arms[key] {
            return cached
        }
        let side = sides[sideIndex]
        var seeds: [(branch: String, positions: [Int])] = []
        var slotByBranch: [String: Int] = [:]
        for group in side.dependentsByEdge[position] {
            let branch = branch(of: group.edge, side: side)
            if let slot = slotByBranch[branch] {
                seeds[slot].positions += group.dependents
            } else {
                slotByBranch[branch] = seeds.count
                seeds.append((branch, group.dependents))
            }
        }
        let result = seeds.map { branch, positions in
            let reached = cache.walks[sideIndex].closure(from: positions, dependents: side.dependents) { _ in false }
            return ArmChanges(branch: branch, changed: reached.compactMap { reached in
                side.draftAt[reached].flatMap { index in
                    Self.isChange(drafts[index]) ? ChangedDependent(draft: index, jumps: side.jumps(at: reached)) : nil
                }
            })
        }
        cache.arms[key] = result
        return result
    }

    /// The retained drafts that transitively depend on an R2-affected decision, through no trigger and no other
    /// R2-affected decision, with that decision's triggers.
    private func inheritedContexts(
        _ contexts: [Int: ContextChange],
        isTrigger: [Bool],
        taken: Set<Int>
    ) -> [Int: ContextChange] {
        let starts = contexts.keys.sorted { drafts[$0].id < drafts[$1].id }
        var sources: [Int: [Int]] = [:]
        for side in sides {
            var walk = DependenceWalk(nodeCount: side.nodeCount)
            let stopsAt = side.draftAt.map { $0.map { isTrigger[$0] || contexts[$0] != nil } ?? false }
            for start in starts {
                guard let node = side.node(of: drafts[start]), let position = side.position(of: node.id) else {
                    continue
                }
                let reached = walk.closure(from: side.dependents[position], dependents: side.dependents) {
                    stopsAt[$0] && $0 != position
                }
                for reachedPosition in reached {
                    guard let index = side.draftAt[reachedPosition], index != start, contexts[index] == nil,
                          !taken.contains(index), isEligible(drafts[index]),
                          sources[index]?.contains(start) != true
                    else { continue }
                    sources[index, default: []].append(start)
                }
            }
        }
        return sources.mapValues { decisions in
            let triggers = Set(decisions.flatMap { contexts[$0]?.triggers ?? [] })
            return ContextChange(
                triggers: triggers.sorted { drafts[$0].id < drafts[$1].id },
                explanation: "Control context changed: runs under \(label(of: decisions[0])), "
                    + "whose control context changed."
            )
        }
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

/// The changed statements under one arm of a controller.
private struct ArmChanges {
    let branch: String
    let changed: [ChangedDependent]
}

private struct SidePosition: Hashable {
    let side: Int
    let position: Int
}

/// The arms found for each controller on each side, and a reusable walk for each side.
private struct CauseCache {
    var arms: [SidePosition: [ArmChanges]] = [:]
    var walks: [DependenceWalk]

    init(sides: [CausalitySide]) {
        walks = sides.map { DependenceWalk(nodeCount: $0.nodeCount) }
    }
}
