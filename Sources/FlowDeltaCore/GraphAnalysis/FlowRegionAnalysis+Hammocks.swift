/// The search behind `FlowRegionAnalysis.hammocks`, which its documentation describes.
struct HammockSearch {
    private struct Candidate {
        let entry: Int
        let kind: FlowRegionKind
        let members: [Bool]
        let positions: [Int]
        let shape: FlowRegionShape
    }

    private let index: FlowGraphIndex
    private let loops: LoopForest
    private let reachable: [Bool]
    private let boundaries: Set<Int>
    /// Post-dominators over normal completion, then `postDominators` when it is a post-dominator tree.
    private let trees: [DominatorTree]

    init(_ index: FlowGraphIndex, dominators: DominatorTree, postDominators: DominatorTree) {
        self.index = index
        loops = LoopForest(index, dominators: dominators)
        reachable = (0 ..< index.nodeCount).map { dominators.isReachable(position: $0) }
        boundaries = Set([index.entryID, index.exitID, index.errorExitID].compactMap(index.position(of:)))
        var trees = [Self.completionTree(index, loops: loops, reachable: reachable)]
        if postDominators.direction == .postDominators {
            trees.append(postDominators)
        }
        self.trees = trees
    }

    func regions() -> [FlowRegion] {
        let candidates = (0 ..< index.nodeCount).compactMap(candidate(at:))
        let ids = candidates.map {
            StableID(namespace: "flow-region", components: [index.nodeIDs[$0.entry].rawValue])
        }
        let sizes = candidates.map { ($0.positions.count, $0.entry) }
        let bySize = candidates.indices.sorted { sizes[$0] < sizes[$1] }
        var parents = [Int?](repeating: nil, count: candidates.count)
        for (rank, child) in bySize.enumerated() {
            let inner = candidates[child]
            parents[child] = bySize[(rank + 1)...].first { parent in
                let outer = candidates[parent]
                return outer.positions.count > inner.positions.count && outer.members[inner.entry]
                    && inner.positions.allSatisfy { outer.members[$0] }
            }
        }
        return candidates.indices.map { position in
            let candidate = candidates[position]
            let entry = index.nodes[candidate.entry]
            return FlowRegion(
                id: ids[position],
                kind: candidate.kind,
                ownerSyntaxID: entry.syntaxIDs.first ?? entry.id,
                entryID: entry.id,
                nodeIDs: candidate.positions.map { index.nodeIDs[$0] },
                parentID: parents[position].map { ids[$0] },
                continuationID: candidate.shape.continuationID,
                earlyExitEdgeIDs: candidate.shape.earlyExitEdgeIDs
            )
        }.sorted { $0.id < $1.id }
    }

    private func candidate(at node: Int) -> Candidate? {
        guard reachable[node], !boundaries.contains(node) else { return nil }
        let loop = loops.loopByHeader[node]
        guard let kind = loop >= 0 ? .loop : branchKind(of: node) else { return nil }
        var inLoop = [Bool](repeating: false, count: index.nodeCount)
        for member in loop >= 0 ? loops.bodyPositions[loop] : [] {
            inLoop[member] = true
        }
        guard let continuation = continuation(of: node, skipping: inLoop) else { return nil }
        var members = [Bool](repeating: false, count: index.nodeCount)
        members[node] = true
        expand(&members, from: node, stoppingAt: continuation)
        for member in inLoop.indices where inLoop[member] && member != continuation {
            members[member] = true
        }
        absorbNodesEnteredByJumps(into: &members, stoppingAt: continuation)
        let positions = members.indices.filter { members[$0] }
        let shape = FlowRegionAnalysis.shape(members: members, entry: node, in: index)
        guard positions.count > 1, shape.isSingleEntry else { return nil }
        return Candidate(entry: node, kind: kind, members: members, positions: positions, shape: shape)
    }

    /// The kind of region a decision at `node` starts, or nil when it decides nothing.
    private func branchKind(of node: Int) -> FlowRegionKind? {
        var targets: Set<Int> = []
        var kinds: Set<FlowEdgeKind> = []
        for edge in index.outgoingEdges[node] where !FlowRegionAnalysis.jumpKinds.contains(index.edges[edge].kind) {
            targets.insert(index.edgeTargets[edge])
            kinds.insert(index.edges[edge].kind)
        }
        guard targets.count > 1, !kinds.isDisjoint(with: FlowRegionAnalysis.decisionKinds) else { return nil }
        if kinds.contains(.switchCase) {
            return .switch
        }
        if kinds.contains(.catchFlow) {
            return .try
        }
        if index.nodes[node].label.hasPrefix("guard ") {
            return .guard
        }
        return index.nodes[node].kind == .condition ? .if : .other
    }

    private func continuation(of node: Int, skipping inLoop: [Bool]) -> Int? {
        for (rank, tree) in trees.enumerated() where tree.isReachable(position: node) {
            var candidate = tree.parent(ofPosition: node)
            while let current = candidate, current < inLoop.count, inLoop[current] {
                candidate = tree.parent(ofPosition: current)
            }
            guard let found = candidate, found != tree.sinkPosition else { continue }
            // Only paths that complete normally may continue at the function's exit.
            if rank == 0 || !boundaries.contains(found) {
                return found
            }
        }
        return nil
    }

    /// Adds every node reachable from `start` without a jump edge, without passing `stop`, a boundary or a member.
    private func expand(_ members: inout [Bool], from start: Int, stoppingAt stop: Int) {
        var pending = [start]
        while let current = pending.popLast() {
            for edge in index.outgoingEdges[current]
                where !FlowRegionAnalysis.jumpKinds.contains(index.edges[edge].kind)
            {
                let target = index.edgeTargets[edge]
                guard target != stop, !boundaries.contains(target), !members[target] else { continue }
                members[target] = true
                pending.append(target)
            }
        }
    }

    /// Adds nodes that jumps from the region enter, such as a `catch` handler, together with everything they reach
    /// without a jump, whenever every node added that way is entered only from the region or each other.
    private func absorbNodesEnteredByJumps(into members: inout [Bool], stoppingAt stop: Int) {
        var pending = jumpTargets(of: members.indices.filter { members[$0] })
        // The attempt that last visited each node, so a rejected attempt needs no cleanup.
        var visitedBy = [Int](repeating: -1, count: index.nodeCount)
        var attempt = 0
        while let target = pending.popLast() {
            guard !members[target], target != stop, !boundaries.contains(target),
                  index.predecessorPositions[target].allSatisfy({ members[$0] })
            else { continue }
            attempt += 1
            visitedBy[target] = attempt
            var added = [target]
            var cursor = 0
            while cursor < added.count {
                for edge in index.outgoingEdges[added[cursor]]
                    where !FlowRegionAnalysis.jumpKinds.contains(index.edges[edge].kind)
                {
                    let next = index.edgeTargets[edge]
                    guard next != stop, !boundaries.contains(next), !members[next], visitedBy[next] != attempt
                    else { continue }
                    visitedBy[next] = attempt
                    added.append(next)
                }
                cursor += 1
            }
            let enclosed = added.allSatisfy { node in
                index.predecessorPositions[node].allSatisfy { members[$0] || visitedBy[$0] == attempt }
            }
            guard enclosed else { continue }
            for node in added {
                members[node] = true
            }
            pending += jumpTargets(of: added)
        }
    }

    /// The targets of the jump edges leaving `nodes`.
    private func jumpTargets(of nodes: [Int]) -> [Int] {
        nodes.flatMap { node in
            index.outgoingEdges[node]
                .filter { FlowRegionAnalysis.jumpKinds.contains(index.edges[$0].kind) }
                .map { index.edgeTargets[$0] }
        }
    }

    /// Post-dominators over normal completion: jump edges are left out and only the function's normal end feeds the
    /// sink, so a node whose every path jumps before that end stays outside the tree.
    private static func completionTree(
        _ index: FlowGraphIndex,
        loops: LoopForest,
        reachable: [Bool]
    ) -> DominatorTree {
        // Where loops end normally, such as the join a loop condition's false edge leads to.
        var loopExits = [Bool](repeating: false, count: index.nodeCount)
        for body in loops.bodyPositions {
            var inBody = [Bool](repeating: false, count: index.nodeCount)
            for node in body {
                inBody[node] = true
            }
            for node in body {
                for edge in index.outgoingEdges[node]
                    where !inBody[index.edgeTargets[edge]]
                    && !FlowRegionAnalysis.jumpKinds.contains(index.edges[edge].kind)
                {
                    loopExits[index.edgeTargets[edge]] = true
                }
            }
        }
        // A break out of a loop is a jump; a break that ends a `switch` case completes it.
        let normal = index.keepingEdges { edge in
            switch index.edges[edge].kind {
            case .returnFlow, .throwFlow, .continueFlow: false
            case .breakFlow: !loopExits[index.edgeTargets[edge]]
            default: true
            }
        }
        return DominatorTree(
            normal,
            entryID: index.entryID,
            exitIDs: normalEnd(of: normal, reachable: reachable).map { [normal.nodeIDs[$0]] } ?? [],
            direction: .postDominators,
            connectsEveryNode: false
        )
    }

    /// Where `normal`, a graph without jump edges, ends: the exit when a reachable node falls through to it,
    /// otherwise the last reachable node in graph order that is entered without a jump and cannot be left without one.
    private static func normalEnd(of normal: FlowGraphIndex, reachable: [Bool]) -> Int? {
        if let exit = normal.position(of: normal.exitID),
           normal.predecessorPositions[exit].contains(where: { reachable[$0] })
        {
            return exit
        }
        return reachable.indices.last { node in
            reachable[node] && normal.successorPositions[node].isEmpty && !normal.predecessorPositions[node].isEmpty
        }
    }
}
