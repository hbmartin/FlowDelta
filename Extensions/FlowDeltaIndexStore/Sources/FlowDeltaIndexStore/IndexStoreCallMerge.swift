import FlowDeltaCore

/// A call that the index store records, between call-graph nodes.
struct IndexedCall {
    let caller: StableID
    let callee: StableID
    /// `.name` when either end matched an internal node only by name; otherwise `.index`, whether an end's symbol
    /// definition located an internal node or the end is external.
    let resolution: CallResolution
    /// The called symbol's simple name, without its type or parameters.
    let calleeName: String
}

/// Merges the index store's calls into a source-derived call graph.
enum IndexStoreCallMerge {
    /// The graph with `calls` merged in:
    /// - A call that no edge covers adds a `.retained` edge with the call's resolution. Several calls between one pair
    ///   are `.index` when any is.
    /// - An edge that an `.index` call covers becomes `.index` and keeps its state. One that only a `.name` call
    ///   covers stays as it is.
    /// - An edge that the target keeps or adds, and that no call covers, is dropped when the index contradicts it:
    ///   - an edge to an external node, when the index links the same caller to an internal node with the same
    ///     simple name;
    ///   - an edge found only by name (`.name`) to a node that the index located, when the index records a call from
    ///     the same caller to a symbol with the callee's simple name.
    ///
    ///   An external node left without edges by a dropped edge is dropped with it.
    static func merge(
        _ calls: [IndexedCall],
        into graph: CallGraph,
        addedNodes: [CallGraphNode],
        locatedNodes: Set<StableID>
    ) -> CallGraph {
        var nodes = Dictionary(graph.nodes.map { ($0.id, $0) }) { first, _ in first }
        for node in addedNodes where nodes[node.id] == nil {
            nodes[node.id] = node
        }
        var indexed: [StableID: CallGraphEdge] = [:]
        var calledNames: [StableID: Set<String>] = [:]
        var internalCalleeNames: [StableID: Set<String>] = [:]
        for call in calls {
            let edge = CallGraphEdge(
                caller: call.caller,
                callee: call.callee,
                state: .retained,
                resolution: call.resolution
            )
            if indexed[edge.id]?.resolution != .index {
                indexed[edge.id] = edge
            }
            calledNames[call.caller, default: []].insert(call.calleeName)
            if let callee = nodes[call.callee], !callee.external {
                internalCalleeNames[call.caller, default: []].insert(IndexStoreSymbolResolver.simpleName(callee.name))
            }
        }

        var edges: [StableID: CallGraphEdge] = [:]
        var droppedCallees: Set<StableID> = []
        for edge in graph.edges where edges[edge.id] == nil {
            if let call = indexed[edge.id] {
                edges[edge.id] = call.resolution == .index ? upgraded(edge) : edge
                continue
            }
            guard edge.state != .removed, let callee = nodes[edge.callee] else {
                edges[edge.id] = edge
                continue
            }
            let name = IndexStoreSymbolResolver.simpleName(callee.name)
            let isContradicted = if callee.external {
                internalCalleeNames[edge.caller]?.contains(name) == true
            } else {
                edge.resolution == .name && locatedNodes.contains(callee.id)
                    && calledNames[edge.caller]?.contains(name) == true
            }
            if isContradicted {
                droppedCallees.insert(edge.callee)
            } else {
                edges[edge.id] = edge
            }
        }
        for (id, edge) in indexed where edges[id] == nil {
            edges[id] = edge
        }

        let ends = Set(edges.values.flatMap { [$0.caller, $0.callee] })
        for id in droppedCallees where nodes[id]?.external == true && !ends.contains(id) {
            nodes[id] = nil
        }
        return CallGraph(nodes: Array(nodes.values), edges: Array(edges.values))
    }

    private static func upgraded(_ edge: CallGraphEdge) -> CallGraphEdge {
        CallGraphEdge(id: edge.id, caller: edge.caller, callee: edge.callee, state: edge.state, resolution: .index)
    }
}
