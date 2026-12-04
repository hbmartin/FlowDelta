import FlowDeltaCore
import FlowDeltaParse
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct MatchedFlowDeltaBuilder: Sendable {
    static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "GraphDelta")

    public init() {}

    /// Builds a changed callable's function delta from its edit script and flow graphs. It runs on a thread with a
    /// deep stack, `DeepStack.run`, and blocks the calling thread until it ends, so a body nested as deep as
    /// `AnalysisLimits.maximumSyntaxDepth` builds on any calling thread.
    public func build(
        entityChange: EntityChange,
        editScript: EditScript?,
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        oldDataGraph: DataFlowGraph? = nil,
        newDataGraph: DataFlowGraph? = nil
    ) -> FunctionFlowDelta {
        DeepStack.run {
            buildOnThisThread(
                entityChange: entityChange,
                editScript: editScript,
                graphs: (oldGraph, newGraph),
                dataGraphs: (oldDataGraph, newDataGraph)
            )
        }
    }

    /// `build` on the calling thread.
    private func buildOnThisThread(
        entityChange: EntityChange,
        editScript: EditScript?,
        graphs: (old: ControlFlowGraph?, new: ControlFlowGraph?),
        dataGraphs: (old: DataFlowGraph?, new: DataFlowGraph?)
    ) -> FunctionFlowDelta {
        let (oldGraph, newGraph) = graphs
        let (oldDataGraph, newDataGraph) = dataGraphs
        let noise = FlowNoiseClassifier(entityChange: entityChange)
        let pairs = nodePairs(
            oldGraph: oldGraph, newGraph: newGraph, editScript: editScript, change: entityChange, noise: noise
        )
        let analyses = DeltaGraphAnalyses(oldGraph: oldGraph, newGraph: newGraph)
        let rewrites = FlowRewriteClassifier(
            entityChange: entityChange,
            editScript: editScript,
            oldGraph: oldGraph,
            newGraph: newGraph,
            oldDataGraph: oldDataGraph,
            newDataGraph: newDataGraph,
            noise: noise
        )
        let edgeDeltas = buildEdgeDeltas(pairs: pairs, oldGraph: oldGraph, newGraph: newGraph)
        let reorderedClauses = Set(edgeDeltas.compactMap { edge -> StableID? in
            guard edge.state == .modified, let new = edge.new, new.kind == .switchCase,
                  edge.old?.label == new.label
            else { return nil }
            return new.target
        })
        var nodeDeltas = buildNodeDeltas(
            pairs: pairs,
            oldGraph: oldGraph.map(Self.firstNodeOfEachID),
            newGraph: newGraph.map(Self.firstNodeOfEachID),
            noise: noise,
            analyses: analyses,
            rewrites: rewrites,
            reorderedClauses: reorderedClauses
        )
        let dataEdgeDeltas = buildDataEdgeDeltas(
            pairs: pairs,
            oldGraph: oldDataGraph,
            newGraph: newDataGraph,
            renames: rewrites.renames
        )
        nodeDeltas = applyingDataCausality(dataEdgeDeltas, to: nodeDeltas)
        nodeDeltas = applyingOverwrittenDefinitions(old: oldDataGraph, new: newDataGraph, to: nodeDeltas)
        // A statement rather than an `if` expression: Swift's coverage counters for that expression come out
        // negative or zero, so this file's measured coverage changed from run to run.
        var dataFlow: FunctionDataFlowDelta?
        if oldDataGraph != nil || newDataGraph != nil {
            dataFlow = FunctionDataFlowDelta(oldGraph: oldDataGraph, newGraph: newDataGraph, edges: dataEdgeDeltas)
        }
        let delta = FunctionFlowDelta(
            id: StableID(
                namespace: "function-delta",
                components: [
                    entityChange.old?.path ?? "",
                    entityChange.new?.path ?? "",
                    entityChange.old?.qualifiedName ?? "",
                    entityChange.new?.qualifiedName ?? ""
                ]
            ),
            entityChange: entityChange,
            editScript: editScript,
            oldGraph: oldGraph,
            newGraph: newGraph,
            nodes: nodeDeltas,
            edges: edgeDeltas,
            dataFlow: dataFlow,
            classifications: classifications(nodes: nodeDeltas, edges: edgeDeltas, analyses: analyses)
        )
        Self.logger.debug(
            "Built delta for \(delta.displayName, privacy: .public): \(delta.nodes.count) nodes, \(delta.edges.count) edges"
        )
        return delta
    }

    /// The graph with only the first node of each ID. Builders never repeat a node ID, but a graph decoded from a
    /// report can, and a delta addresses its nodes by ID.
    static func firstNodeOfEachID(_ graph: ControlFlowGraph) -> ControlFlowGraph {
        var seen: Set<StableID> = []
        let nodes = graph.nodes.filter { seen.insert($0.id).inserted }
        guard nodes.count < graph.nodes.count else { return graph }
        return ControlFlowGraph(
            entityID: graph.entityID,
            nodes: nodes,
            edges: graph.edges,
            entryID: graph.entryID,
            exitID: graph.exitID,
            errorExitID: graph.errorExitID,
            regions: graph.regions
        )
    }

    func deltaNodeID(old: StableID?, new: StableID?) -> StableID {
        StableID(namespace: "flow-node-delta", components: [old?.rawValue ?? "", new?.rawValue ?? ""])
    }

    func deltaEdgeID(old: StableID?, new: StableID?) -> StableID {
        StableID(namespace: "flow-edge-delta", components: [old?.rawValue ?? "", new?.rawValue ?? ""])
    }

    func deltaDataEdgeID(old: StableID?, new: StableID?) -> StableID {
        StableID(namespace: "data-edge-delta", components: [old?.rawValue ?? "", new?.rawValue ?? ""])
    }
}

struct NodePair {
    let old: FlowNode
    let new: FlowNode
    let confidence: MatchConfidence
}

struct NodeDraft {
    let id: StableID
    let old: FlowNode?
    let new: FlowNode?
    var state: DeltaState
    let confidence: MatchConfidence?
    var noise: FlowNoiseLevel?
    var causality: [CausalityLink] = []
}
