import FlowDeltaCore
import FlowDeltaParse
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct MatchedFlowDeltaBuilder: Sendable {
    static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "GraphDelta")

    public init() {}

    public func build(
        entityChange: EntityChange,
        editScript: EditScript?,
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        oldDataGraph: DataFlowGraph? = nil,
        newDataGraph: DataFlowGraph? = nil
    ) -> FunctionFlowDelta {
        let noise = FlowNoiseClassifier(entityChange: entityChange)
        let pairs = nodePairs(
            oldGraph: oldGraph, newGraph: newGraph, editScript: editScript, change: entityChange, noise: noise
        )
        var nodeDeltas = buildNodeDeltas(
            pairs: pairs,
            oldGraph: oldGraph,
            newGraph: newGraph,
            noise: noise
        )
        let edgeDeltas = buildEdgeDeltas(
            pairs: pairs,
            oldGraph: oldGraph,
            newGraph: newGraph
        )
        let dataEdgeDeltas = buildDataEdgeDeltas(
            pairs: pairs,
            oldGraph: oldDataGraph,
            newGraph: newDataGraph
        )
        nodeDeltas = applyingDataCausality(dataEdgeDeltas, to: nodeDeltas)
        let dataFlow: FunctionDataFlowDelta? = if oldDataGraph != nil || newDataGraph != nil {
            FunctionDataFlowDelta(oldGraph: oldDataGraph, newGraph: newDataGraph, edges: dataEdgeDeltas)
        } else {
            nil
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
            classifications: classifications(nodes: nodeDeltas, edges: edgeDeltas)
        )
        Self.logger.debug(
            "Built delta for \(delta.displayName, privacy: .public): \(delta.nodes.count) nodes, \(delta.edges.count) edges"
        )
        return delta
    }

    func classifications(
        nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta]
    ) -> [FlowChangeClassification] {
        var result: Set<FlowChangeClassification> = []
        var addedCondition = false
        var removedCondition = false
        for node in nodes {
            let value = node.new ?? node.old
            if node.state == .added, value?.kind == .condition, value?.label.hasPrefix("guard ") == true {
                result.insert(.guardInserted)
            }
            if node.state == .modified, value?.kind == .condition {
                result.insert(.conditionChanged)
            }
            if node.state == .added, value?.kind == .condition {
                addedCondition = true
            }
            if node.state == .removed, value?.kind == .condition {
                removedCondition = true
            }
            if node.state == .added, value?.label.hasPrefix("return") == true {
                result.insert(.earlyReturnAdded)
            }
            if node.state == .added, value?.kind == .condition || value?.kind == .switchCase {
                result.insert(.branchAdded)
            }
            if node.state == .removed, value?.kind == .condition || value?.kind == .switchCase {
                result.insert(.branchRemoved)
            }
        }
        if addedCondition, removedCondition {
            result.insert(.conditionChanged)
        }
        if edges.contains(where: { $0.state != .retained && ($0.new ?? $0.old)?.kind == .loopBack }) {
            result.insert(.loopChanged)
        }
        if edges.contains(where: { $0.state == .added && $0.new?.kind == .throwFlow }) {
            result.insert(.errorPathAdded)
        }
        return Array(result)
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
