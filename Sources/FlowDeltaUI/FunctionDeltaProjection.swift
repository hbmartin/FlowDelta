import FlowDeltaCore
import Foundation

struct FunctionDeltaProjection {
    let graph: ControlFlowGraph
    let states: [StableID: DeltaState]
    let edgeStates: [StableID: DeltaState]
    let nodeDeltas: [StableID: FlowNodeDelta]
    private let oldToDelta: [StableID: StableID]
    private let newToDelta: [StableID: StableID]

    /// The delta node drawn with its delta ID. An affected node's label gains a line naming how it is affected, such
    /// as "via control + data"; its ring and accessibility label already say that it is.
    private static func projectedNode(for nodeDelta: FlowNodeDelta) -> FlowNode? {
        guard let node = nodeDelta.new ?? nodeDelta.old else { return nil }
        let bases = Set(nodeDelta.causality.map(\.basis)).sorted { $0.rawValue < $1.rawValue }
        let suffix = nodeDelta.state == .affected && !bases.isEmpty
            ? "\nvia \(bases.map(\.rawValue).joined(separator: " + "))"
            : ""
        return FlowNode(
            id: nodeDelta.id,
            kind: node.kind,
            label: node.label + suffix,
            sourceRanges: node.sourceRanges,
            syntaxIDs: node.syntaxIDs,
            sourceOrder: node.sourceOrder,
            synthesis: node.synthesis
        )
    }

    init(_ delta: FunctionFlowDelta) {
        var oldToDelta: [StableID: StableID] = [:]
        var newToDelta: [StableID: StableID] = [:]
        var projectedNodes: [FlowNode] = []
        var states: [StableID: DeltaState] = [:]
        var nodeDeltas: [StableID: FlowNodeDelta] = [:]
        for nodeDelta in delta.nodes {
            if let old = nodeDelta.old {
                oldToDelta[old.id] = nodeDelta.id
            }
            if let new = nodeDelta.new {
                newToDelta[new.id] = nodeDelta.id
            }
            guard let node = Self.projectedNode(for: nodeDelta) else { continue }
            projectedNodes.append(node)
            states[nodeDelta.id] = nodeDelta.state
            nodeDeltas[nodeDelta.id] = nodeDelta
        }

        var projectedEdges: [FlowEdge] = []
        var edgeStates: [StableID: DeltaState] = [:]
        for edgeDelta in delta.edges {
            guard let edge = edgeDelta.new ?? edgeDelta.old else { continue }
            let mapping = edgeDelta.new == nil ? oldToDelta : newToDelta
            guard let source = mapping[edge.source], let target = mapping[edge.target] else { continue }
            projectedEdges.append(FlowEdge(
                id: edgeDelta.id,
                source: source,
                target: target,
                kind: edge.kind,
                label: edge.label
            ))
            edgeStates[edgeDelta.id] = edgeDelta.state
        }
        for edgeDelta in delta.dataFlow?.edges ?? [] {
            guard let edge = edgeDelta.new ?? edgeDelta.old else { continue }
            let mapping = edgeDelta.new == nil ? oldToDelta : newToDelta
            guard let source = mapping[edge.definition], let target = mapping[edge.use] else { continue }
            projectedEdges.append(FlowEdge(
                id: edgeDelta.id,
                source: source,
                target: target,
                kind: .dataDependency,
                label: edge.symbol
            ))
            edgeStates[edgeDelta.id] = edgeDelta.state
        }

        let entry = Self.projectedSpecialID(
            new: delta.newGraph?.entryID,
            old: delta.oldGraph?.entryID,
            newMapping: newToDelta,
            oldMapping: oldToDelta,
            nodes: projectedNodes
        )
        let exit = Self.projectedSpecialID(
            new: delta.newGraph?.exitID,
            old: delta.oldGraph?.exitID,
            newMapping: newToDelta,
            oldMapping: oldToDelta,
            nodes: projectedNodes
        )
        let errorExit = Self.projectedSpecialID(
            new: delta.newGraph?.errorExitID,
            old: delta.oldGraph?.errorExitID,
            newMapping: newToDelta,
            oldMapping: oldToDelta,
            nodes: projectedNodes
        )
        graph = ControlFlowGraph(
            entityID: delta.id,
            nodes: projectedNodes,
            edges: projectedEdges,
            entryID: entry,
            exitID: exit,
            errorExitID: errorExit
        ).withoutUnreachedErrorExit
        if graph.node(id: errorExit) == nil {
            states[errorExit] = nil
            nodeDeltas[errorExit] = nil
        }
        self.states = states
        self.edgeStates = edgeStates
        self.nodeDeltas = nodeDeltas
        self.oldToDelta = oldToDelta
        self.newToDelta = newToDelta
    }

    func deltaID(forSourceID id: StableID) -> StableID? {
        let old = oldToDelta[id]
        let new = newToDelta[id]
        // A positional source ID can identify different statements on the two sides.
        if let old, let new, old != new {
            return nil
        }
        return new ?? old
    }

    func forwardSlice(from id: StableID) -> Set<StableID> {
        var result: Set<StableID> = [id]
        var pending = [id]
        while let current = pending.popLast() {
            for edge in graph.outgoing(from: current) where result.insert(edge.target).inserted {
                pending.append(edge.target)
            }
        }
        return result
    }

    func backwardSlice(from id: StableID) -> Set<StableID> {
        var result: Set<StableID> = [id]
        var pending = [id]
        while let current = pending.popLast() {
            for edge in graph.incoming(to: current) where result.insert(edge.source).inserted {
                pending.append(edge.source)
            }
        }
        return result
    }

    private static func projectedSpecialID(
        new: StableID?,
        old: StableID?,
        newMapping: [StableID: StableID],
        oldMapping: [StableID: StableID],
        nodes: [FlowNode]
    ) -> StableID {
        if let new, let id = newMapping[new] {
            return id
        }
        if let old, let id = oldMapping[old] {
            return id
        }
        return nodes.first?.id ?? StableID(namespace: "empty-flow", components: ["node"])
    }
}

extension ControlFlowGraph {
    /// The graph as the review draws it: without its error exit when no edge reaches it, so a function that throws
    /// nothing shows no error exit. Delta, the base and the target graph all follow this rule.
    var withoutUnreachedErrorExit: ControlFlowGraph {
        guard nodes.contains(where: { $0.id == errorExitID && $0.kind == .errorExit }),
              !edges.contains(where: { $0.source == errorExitID || $0.target == errorExitID })
        else { return self }
        return ControlFlowGraph(
            entityID: entityID,
            nodes: nodes.filter { $0.id != errorExitID },
            edges: edges,
            entryID: entryID,
            exitID: exitID,
            errorExitID: errorExitID,
            regions: regions
        )
    }
}
