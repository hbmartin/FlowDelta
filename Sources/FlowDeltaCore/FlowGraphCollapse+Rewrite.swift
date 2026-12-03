/// Builds the collapsed function `FlowGraphCollapse` describes: summary nodes in place of collapsed regions, and
/// edges rerouted to them and merged.
struct CollapseRewriter {
    /// A node as drawn: a delta node by position, or a summary by number.
    private enum DrawnNode: Hashable {
        case node(Int)
        case summary(Int)
    }

    private struct GroupKey: Hashable {
        let source: DrawnNode
        let target: DrawnNode
    }

    let index: CollapseNodeIndex
    /// For each node position, the summary that hides it, or -1.
    let owner: [Int]
    let summaries: [FlowCollapsedRegion]
    /// Each summary's node positions.
    let chosen: [[Int]]

    func rewrite(_ function: FunctionFlowDelta) -> FunctionFlowDelta {
        var nodes = function.nodes.indices.filter { owner[$0] < 0 }.map { function.nodes[$0] }
        nodes += summaries.indices.map(summaryNode)
        let dataFlow = function.dataFlow.map { flow in
            FunctionDataFlowDelta(
                oldGraph: flow.oldGraph,
                newGraph: flow.newGraph,
                edges: rewriteDataEdges(flow.edges)
            )
        }
        return FunctionFlowDelta(
            id: function.id,
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph,
            nodes: nodes,
            edges: rewriteControlEdges(function.edges),
            dataFlow: dataFlow,
            classifications: function.classifications
        )
    }

    // MARK: Nodes

    private func summaryNode(_ summary: Int) -> FlowNodeDelta {
        let region = summaries[summary]
        let members = chosen[summary].map { index.nodes[$0] }
        return FlowNodeDelta(
            id: region.id,
            old: Self.summaryFlowNode(region, members: members.compactMap(\.old)),
            new: Self.summaryFlowNode(region, members: members.compactMap(\.new)),
            state: .retained
        )
    }

    /// The summary as one side draws it: one range spanning its nodes' ranges, at the earliest of their places.
    private static func summaryFlowNode(_ region: FlowCollapsedRegion, members: [FlowNode]) -> FlowNode? {
        guard let order = members.map(\.sourceOrder).min() else { return nil }
        let ranges = members.flatMap(\.sourceRanges)
        var span: [SourceRange] = []
        if let start = ranges.map(\.start).min(), let end = ranges.map(\.end).max() {
            span = [SourceRange(start: start, end: end)]
        }
        return FlowNode(id: region.id, kind: .basicBlock, label: region.label, sourceRanges: span, sourceOrder: order)
    }

    // MARK: Edges

    private func drawn(_ position: Int) -> DrawnNode {
        owner[position] < 0 ? .node(position) : .summary(owner[position])
    }

    private func id(of node: DrawnNode) -> StableID {
        switch node {
        case let .node(position): index.nodes[position].id
        case let .summary(summary): summaries[summary].id
        }
    }

    /// The node's ID on one side: a summary's own ID, or the delta node's base or target node ID.
    private func sideID(of node: DrawnNode, onTarget: Bool) -> StableID? {
        switch node {
        case let .node(position): onTarget ? index.nodes[position].new?.id : index.nodes[position].old?.id
        case let .summary(summary): summaries[summary].id
        }
    }

    /// Groups the edges with an end in a summary by the drawn nodes they join, in input order, and passes the rest
    /// through. Edges inside one summary disappear; edges whose ends the delta lacks pass through untouched.
    private func grouping<Edge>(
        _ edges: [Edge],
        ends: (Edge) -> (source: StableID, target: StableID, onTarget: Bool)?
    ) -> (kept: [Edge], groups: [(key: GroupKey, members: [Edge])]) {
        var kept: [Edge] = []
        var groups: [(key: GroupKey, members: [Edge])] = []
        var groupByKey: [GroupKey: Int] = [:]
        for edge in edges {
            guard let sides = ends(edge),
                  let positions = index.ends(source: sides.source, target: sides.target, onTarget: sides.onTarget)
            else {
                kept.append(edge)
                continue
            }
            let key = GroupKey(source: drawn(positions.source), target: drawn(positions.target))
            if case .node = key.source, case .node = key.target {
                kept.append(edge)
            } else if key.source != key.target {
                if let group = groupByKey[key] {
                    groups[group].members.append(edge)
                } else {
                    groupByKey[key] = groups.count
                    groups.append((key, [edge]))
                }
            }
        }
        return (kept, groups)
    }

    private func rewriteControlEdges(_ edges: [FlowEdgeDelta]) -> [FlowEdgeDelta] {
        let (kept, groups) = grouping(edges) { delta in
            (delta.new ?? delta.old).map { ($0.source, $0.target, delta.new != nil) }
        }
        return kept + groups.compactMap { key, members in
            let drawnEdges = members.compactMap { $0.new ?? $0.old }
            let edgeID = StableID(
                namespace: "flow-collapse-edge",
                components: [id(of: key.source), id(of: key.target)].map(\.rawValue)
            )
            let kind = Self.common(drawnEdges.map(\.kind)) ?? .fallthrough
            let label = Self.common(drawnEdges.map(\.label)).flatMap(\.self)
            let edge = { (onTarget: Bool) -> FlowEdge? in
                guard members.contains(where: { (onTarget ? $0.new : $0.old) != nil }),
                      let source = sideID(of: key.source, onTarget: onTarget),
                      let target = sideID(of: key.target, onTarget: onTarget)
                else { return nil }
                return FlowEdge(id: edgeID, source: source, target: target, kind: kind, label: label)
            }
            let new = edge(true)
            let old = edge(false)
            guard new != nil || old != nil else { return nil }
            return FlowEdgeDelta(id: edgeID, old: old, new: new, state: Self.mergedState(members.map(\.state)))
        }
    }

    private func rewriteDataEdges(_ edges: [DataFlowEdgeDelta]) -> [DataFlowEdgeDelta] {
        let (kept, groups) = grouping(edges) { delta in
            (delta.new ?? delta.old).map { ($0.definition, $0.use, delta.new != nil) }
        }
        return kept + groups.compactMap { key, members in
            let symbols = Set(members.compactMap { ($0.new ?? $0.old)?.symbol }).sorted()
            let edgeID = StableID(
                namespace: "flow-collapse-data-edge",
                components: [id(of: key.source), id(of: key.target)].map(\.rawValue)
            )
            let edge = { (onTarget: Bool) -> DataFlowEdge? in
                guard members.contains(where: { (onTarget ? $0.new : $0.old) != nil }),
                      let definition = sideID(of: key.source, onTarget: onTarget),
                      let use = sideID(of: key.target, onTarget: onTarget)
                else { return nil }
                return DataFlowEdge(
                    id: edgeID,
                    symbol: symbols.joined(separator: ", "),
                    definition: definition,
                    use: use
                )
            }
            let new = edge(true)
            let old = edge(false)
            guard new != nil || old != nil else { return nil }
            return DataFlowEdgeDelta(id: edgeID, old: old, new: new, state: Self.mergedState(members.map(\.state)))
        }
    }

    /// The one value every element has, or nil when they differ or there are none.
    private static func common<Value: Equatable>(_ values: [Value]) -> Value? {
        guard let first = values.first, values.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    /// Merged edges in one state keep it; edges in different states read as modified.
    private static func mergedState(_ states: [DeltaState]) -> DeltaState {
        common(states) ?? .modified
    }
}
