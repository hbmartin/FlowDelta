import FlowDeltaCore

/// A call that a compiler or SCIP index records, between call-graph nodes.
public struct IndexedCall: Hashable, Sendable {
    public let caller: StableID
    public let callee: StableID
    /// `.name` when either end matched an internal node only by name; otherwise `.index`, whether an end's symbol
    /// definition located an internal node or the end is external.
    public let resolution: CallResolution
    /// The called symbol's simple name, without its type or parameters.
    public let calleeName: String

    public init(caller: StableID, callee: StableID, resolution: CallResolution, calleeName: String) {
        self.caller = caller
        self.callee = callee
        self.resolution = resolution
        self.calleeName = calleeName
    }
}

/// The part of a call's identity available even when its definition could not be located.
public struct IndexedNamedCall: Hashable, Sendable {
    public let caller: StableID
    public let name: String

    /// The call from `caller` to the callable `name` names, by its simple name (`IndexedCallMerge.simpleName(_:)`).
    public init(caller: StableID, name: String) {
        self.caller = caller
        self.name = IndexedCallMerge.simpleName(name)
    }
}

/// Merges an index's calls, from a compiler index store or a SCIP index, into a source-derived call graph.
public enum IndexedCallMerge {
    /// The name without its parameter clause and without the types or modules before its last `.`: `add` for
    /// `Cart.add(n: Int)` or `<Cart as Display>.fmt(&self)`.
    public static func simpleName(_ name: String) -> String {
        let withoutParameters = name.split(separator: "(", maxSplits: 1).first.map(String.init) ?? name
        return withoutParameters.split(separator: ".").last.map(String.init) ?? withoutParameters
    }

    /// The graph with `calls` merged in:
    /// - A call that no edge covers adds a `.retained` edge with the call's resolution. Several calls between one pair
    ///   are `.index` when any is.
    /// - An edge that an `.index` call covers becomes `.index` and keeps its state. One that only a `.name` call
    ///   covers stays as it is.
    /// - An edge that the target keeps or adds, and that no call covers, is dropped when a precise indexed call
    ///   contradicts it:
    ///   - an edge to an external node, when the index links the same caller to an internal node with the same
    ///     simple name;
    ///   - an edge found only by name (`.name`) to a node that the index located, when the index records a call from
    ///     the same caller to a symbol with the callee's simple name.
    ///
    ///   Uncertain occurrences protect the caller and name from contradiction. An external node left without edges
    ///   by a dropped edge is dropped with it.
    public static func merge(
        _ calls: [IndexedCall],
        into graph: CallGraph,
        addedNodes: [CallGraphNode],
        locatedNodes: Set<StableID>,
        uncertainCalls: Set<IndexedNamedCall> = []
    ) -> CallGraph {
        var nodes = Dictionary(graph.nodes.map { ($0.id, $0) }) { first, _ in first }
        for node in addedNodes where nodes[node.id] == nil {
            nodes[node.id] = node
        }
        let indexed = IndexedEvidence(calls, nodes: nodes, sourceEdges: graph.edges)
        var edges: [StableID: CallGraphEdge] = [:]
        var droppedCallees: Set<StableID> = []
        for edge in graph.edges where edges[edge.id] == nil {
            if let call = indexed.edges[edge.id] {
                edges[edge.id] = call.resolution == .index ? upgraded(edge) : edge
                continue
            }
            guard edge.state != .removed, let callee = nodes[edge.callee] else {
                edges[edge.id] = edge
                continue
            }
            let named = IndexedNamedCall(caller: edge.caller, name: callee.name)
            if !uncertainCalls.contains(named), indexed.contradicts(edge, callee: callee, locatedNodes: locatedNodes) {
                droppedCallees.insert(edge.callee)
            } else {
                edges[edge.id] = edge
            }
        }
        for (id, edge) in indexed.edges where edges[id] == nil {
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

    /// Overlays verified target calls. A caller may remove only the heuristic edges whose sites it accounted for.
    package static func mergeVerifiedTarget(
        _ calls: [IndexedCall], into graph: CallGraph, addedNodes: [CallGraphNode], replacingEdges: Set<StableID>
    ) -> CallGraph {
        var nodes = Dictionary(graph.nodes.map { ($0.id, $0) }) { first, _ in first }
        var edges = Dictionary(graph.edges.map { ($0.id, $0) }) { first, _ in first }
        var displaced: Set<StableID> = []
        for id in replacingEdges {
            guard let edge = edges[id], edge.state != .removed else { continue }
            edges[id] = nil
            displaced.insert(edge.callee)
        }
        for call in calls {
            let candidate = CallGraphEdge(
                caller: call.caller,
                callee: call.callee,
                state: .retained,
                resolution: .index
            )
            let state = edges[candidate.id]?.state
            edges[candidate.id] = CallGraphEdge(
                id: candidate.id,
                caller: call.caller,
                callee: call.callee,
                state: state == .removed ? .retained : state ?? .retained,
                resolution: .index
            )
        }
        let endpoints = Set(edges.values.flatMap { [$0.caller, $0.callee] })
        for node in addedNodes where nodes[node.id] == nil && endpoints.contains(node.id) {
            nodes[node.id] = node
        }
        for id in displaced where nodes[id]?.external == true && !endpoints.contains(id) {
            nodes[id] = nil
        }
        return CallGraph(nodes: Array(nodes.values), edges: Array(edges.values))
    }
}

private struct IndexedEvidence {
    private(set) var edges: [StableID: CallGraphEdge] = [:]
    private var internalCalls: Set<IndexedNamedCall> = []
    private var externalCalls: Set<IndexedNamedCall> = []

    init(_ calls: [IndexedCall], nodes: [StableID: CallGraphNode], sourceEdges: [CallGraphEdge]) {
        let sourceExternalCalls: Set<IndexedNamedCall> = Set(sourceEdges.compactMap { edge in
            guard edge.state != .removed, let callee = nodes[edge.callee], callee.external else { return nil }
            return IndexedNamedCall(caller: edge.caller, name: callee.name)
        })
        for call in calls {
            let named = IndexedNamedCall(caller: call.caller, name: call.calleeName)
            if call.resolution == .name, sourceExternalCalls.contains(named) {
                continue
            }
            let edge = CallGraphEdge(
                caller: call.caller,
                callee: call.callee,
                state: .retained,
                resolution: call.resolution
            )
            if edges[edge.id]?.resolution != .index {
                edges[edge.id] = edge
            }
            guard call.resolution == .index, let callee = nodes[call.callee] else { continue }
            if callee.external {
                externalCalls.insert(named)
            } else {
                internalCalls.insert(named)
            }
        }
    }

    func contradicts(_ edge: CallGraphEdge, callee: CallGraphNode, locatedNodes: Set<StableID>) -> Bool {
        let named = IndexedNamedCall(caller: edge.caller, name: callee.name)
        if callee.external {
            return internalCalls.contains(named) && !externalCalls.contains(named)
        }
        return edge.resolution == .name && locatedNodes.contains(callee.id)
            && (internalCalls.contains(named) || externalCalls.contains(named))
    }
}
