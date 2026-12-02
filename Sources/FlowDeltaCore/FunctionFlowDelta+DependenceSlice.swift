public extension FunctionFlowDelta {
    /// The node deltas a dependence slice from `nodeID` reaches, nearest first. Forward, it follows each node to the
    /// statements it decides and the uses of its definitions; backward, to the decisions that decide it and the
    /// definitions it reads. The result starts with `nodeID`, then the nodes one dependence away, then two, and so
    /// on, sorted by ID within each distance. At most `limit` IDs, so a slice cut short keeps the nodes nearest the
    /// start; empty when `nodeID` is not a node delta of this function. Unlike `forwardSlice(from:)`, which follows
    /// every control edge, this follows only dependences.
    ///
    /// A dependence is a control dependence in either graph (see `ControlDependence`; a `try` that may throw is not a
    /// decision) or a data edge in either data-flow graph, from definition to use. Each maps to the node deltas of
    /// its endpoints, so a slice crosses between the old and new graphs through the nodes they share. Entries, exits
    /// and error exits are never reached. The graphs are analyzed on each call, so keep the result.
    func dependenceSlice(
        from nodeID: StableID,
        direction: FlowSliceDirection = .forward,
        limit: Int = 256
    ) -> [StableID] {
        guard limit > 0, nodes.contains(where: { $0.id == nodeID }) else { return [] }
        let next = dependenceAdjacency(direction: direction)
        var result = [nodeID]
        var seen: Set<StableID> = [nodeID]
        var frontier = [nodeID]
        while !frontier.isEmpty, result.count < limit {
            var reached: [StableID] = []
            for id in frontier {
                for target in next[id, default: []] where seen.insert(target).inserted {
                    reached.append(target)
                }
            }
            reached.sort()
            result += reached.prefix(limit - result.count)
            frontier = reached
        }
        return result
    }

    /// Each node delta's dependences in `direction`, between node deltas that are not entries or exits.
    private func dependenceAdjacency(direction: FlowSliceDirection) -> [StableID: Set<StableID>] {
        var deltaByOld: [StableID: StableID] = [:]
        var deltaByNew: [StableID: StableID] = [:]
        for node in nodes where node.old?.isSynthetic != true && node.new?.isSynthetic != true {
            if let old = node.old {
                deltaByOld[old.id] = deltaByOld[old.id] ?? node.id
            }
            if let new = node.new {
                deltaByNew[new.id] = deltaByNew[new.id] ?? node.id
            }
        }
        var next: [StableID: Set<StableID>] = [:]
        func add(_ source: StableID?, _ target: StableID?) {
            guard let source, let target, source != target else { return }
            switch direction {
            case .forward: next[source, default: []].insert(target)
            case .backward: next[target, default: []].insert(source)
            }
        }
        for (graph, deltaIDs) in [(oldGraph, deltaByOld), (newGraph, deltaByNew)] {
            guard let graph else { continue }
            let dependence = FlowGraphAnalysis(graph).controlDependence
            for node in graph.nodes {
                for dependent in dependence.dependents(of: node.id) {
                    add(deltaIDs[node.id], deltaIDs[dependent])
                }
            }
        }
        for edge in dataFlow?.edges ?? [] {
            if let old = edge.old {
                add(deltaByOld[old.definition], deltaByOld[old.use])
            }
            if let new = edge.new {
                add(deltaByNew[new.definition], deltaByNew[new.use])
            }
        }
        return next
    }
}
