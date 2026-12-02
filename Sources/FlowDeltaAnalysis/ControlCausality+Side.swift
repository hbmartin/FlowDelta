import FlowDeltaCore

/// The nodes that depend on one controller through one of its edges.
struct EdgeDependents {
    let edge: FlowEdge
    /// The dependents' positions, in graph order.
    var dependents: [Int]
}

/// One graph's control dependence by position, with the draft each node belongs to.
struct CausalitySide {
    static let jumpKinds: Set<FlowEdgeKind> = [.returnFlow, .breakFlow, .continueFlow, .throwFlow]

    let isNew: Bool
    let analysis: FlowGraphAnalysis
    /// The draft index of each node, by position in graph order.
    let draftAt: [Int?]
    /// The nodes that directly depend on each node, by position, in graph order.
    let dependents: [[Int]]
    /// Each controller's dependents grouped by the edge they depend through, in the order the groups first appear.
    let dependentsByEdge: [[EdgeDependents]]
    private let positions: [StableID: Int]

    /// Indexes `analysis`, reading every control dependence once, so each later query is local to a controller.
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
        var dependents = [[Int]](repeating: [], count: ids.count)
        var byEdge = [[EdgeDependents]](repeating: [], count: ids.count)
        var slotByEdge: [StableID: Int] = [:]
        for (position, id) in ids.enumerated() {
            for dependency in analysis.controlDependence.controllers(of: id) {
                guard let controller = positions[dependency.controller] else { continue }
                if dependents[controller].last != position {
                    dependents[controller].append(position)
                }
                if let slot = slotByEdge[dependency.edge.id] {
                    byEdge[controller][slot].dependents.append(position)
                } else {
                    slotByEdge[dependency.edge.id] = byEdge[controller].count
                    byEdge[controller].append(EdgeDependents(edge: dependency.edge, dependents: [position]))
                }
            }
        }
        self.dependents = dependents
        dependentsByEdge = byEdge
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

    /// Whether the node has a `conditionTrue` edge; a decision without one, as a `repeat`-`while` condition, takes
    /// its `loopBack` edge when it holds.
    func hasTrueEdge(from id: StableID) -> Bool {
        analysis.index.outgoing(from: id).contains { $0.kind == .conditionTrue }
    }

    // MARK: Clauses

    /// For a `case` or `catch` clause, what depends on its dispatcher's edges into the clause, into the clauses
    /// matched after it, and that no clause takes: a switch's no-match edge, or the edge of an error no clause
    /// catches. Clauses match in order, so a change to one changes which values the later ones and the default see.
    /// A `default` (or Python's `case _`) is matched last wherever it is written.
    func clauseDependents(of clause: FlowNode) -> [Int] {
        guard clause.kind == .switchCase || clause.kind == .catchBlock else { return [] }
        var result: [Int] = []
        for entering in analysis.index.incoming(to: clause.id)
            where entering.kind == .switchCase || entering.kind == .catchFlow
        {
            guard let dispatcher = positions[entering.source] else { continue }
            for group in dependentsByEdge[dispatcher] where isMatched(group.edge, after: clause) {
                result += group.dependents
            }
        }
        return result
    }

    /// Whether the dispatcher takes `edge` only once `clause` has had its chance to match.
    private func isMatched(_ edge: FlowEdge, after clause: FlowNode) -> Bool {
        if edge.target == clause.id {
            return true
        }
        guard let target = analysis.index.node(id: edge.target),
              target.kind == .switchCase || target.kind == .catchBlock
        else { return true }
        guard !Self.isDefault(clause) else { return false }
        return Self.isDefault(target) || target.sourceOrder > clause.sourceOrder
    }

    static func isDefault(_ clause: FlowNode) -> Bool {
        let label = clause.label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return label.hasPrefix("default") || label.hasPrefix("@unknown default") || label == "case _"
            || label == "case _:"
    }

    // MARK: Jumps

    /// Whether the node at `position` leaves its sequence by a return, break, continue or throw, directly or through
    /// the `defer` or `finally` copies it runs on the way. A `try` that may throw does not jump (its edge is
    /// implicit), nor does the last statement of a Swift `case`, whose `break` into the switch's join is implied.
    func jumps(at position: Int) -> Bool {
        let start = analysis.index.nodeIDs[position]
        let isBreak = analysis.index.node(id: start).map { MatchedFlowDeltaBuilder.startsWith("break", $0.label) }
        var visited: Set<StableID> = [start]
        var pending = [start]
        while let current = pending.popLast() {
            for edge in analysis.index.outgoing(from: current)
                where !analysis.implicitExceptionEdgeIDs.contains(edge.id)
            {
                let target = analysis.index.node(id: edge.target)
                if Self.jumpKinds.contains(edge.kind) {
                    let endsCase = edge.kind == .breakFlow && isBreak != true
                        && target?.synthesis?.role == FlowNodeSynthesis.switchJoin
                    if !endsCase {
                        return true
                    }
                } else if target?.synthesis?.role == FlowNodeSynthesis.deferCopy, visited.insert(edge.target).inserted {
                    pending.append(edge.target)
                }
            }
        }
        return false
    }
}

/// A depth-first closure over control-dependence positions that reuses its visited marks between walks.
struct DependenceWalk {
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
