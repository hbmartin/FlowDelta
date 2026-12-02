import FlowDeltaCore
import Foundation

extension MatchedFlowDeltaBuilder {
    func buildNodeDeltas(
        pairs: [NodePair],
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        noise: FlowNoiseClassifier,
        rewrites: FlowRewriteClassifier? = nil
    ) -> [FlowNodeDelta] {
        let oldPaired = Set(pairs.map(\.old.id))
        let newPaired = Set(pairs.map(\.new.id))
        var drafts: [NodeDraft] = pairs.map { pair in
            let classification = noise.classify(old: pair.old, new: pair.new)
            return NodeDraft(
                id: deltaNodeID(old: pair.old.id, new: pair.new.id),
                old: pair.old,
                new: pair.new,
                state: classification.state,
                confidence: pair.confidence,
                noise: classification.noise
            )
        }
        drafts.append(contentsOf: (oldGraph?.nodes ?? []).filter { !oldPaired.contains($0.id) }.map {
            NodeDraft(id: deltaNodeID(old: $0.id, new: nil), old: $0, new: nil, state: .removed, confidence: nil)
        })
        drafts.append(contentsOf: (newGraph?.nodes ?? []).filter { !newPaired.contains($0.id) }.map {
            NodeDraft(id: deltaNodeID(old: nil, new: $0.id), old: nil, new: $0, state: .added, confidence: nil)
        })
        rewrites?.classify(&drafts)

        let pairedByOld = Dictionary(uniqueKeysWithValues: pairs.map { ($0.old.id, $0.new.id) })
        let draftIndexByOld = Dictionary(uniqueKeysWithValues: drafts.enumerated().compactMap { index, draft in
            draft.old.map { ($0.id, index) }
        })
        let draftIndexByNew = Dictionary(uniqueKeysWithValues: drafts.enumerated().compactMap { index, draft in
            draft.new.map { ($0.id, index) }
        })

        var linksByIndex: [Int: [CausalityLink]] = [:]
        for (triggerIndex, trigger) in drafts.enumerated() {
            guard trigger.old?.kind == .condition || trigger.new?.kind == .condition,
                  trigger.state == .added || trigger.state == .removed || trigger.state == .modified
            else { continue }
            var affectedIndices: Set<Int> = []
            if let newID = trigger.new?.id, let newGraph {
                for reachable in reachableNodes(from: newID, graph: newGraph) {
                    if let index = draftIndexByNew[reachable] {
                        affectedIndices.insert(index)
                    }
                }
            }
            if let oldID = trigger.old?.id, let oldGraph {
                for reachable in reachableNodes(from: oldID, graph: oldGraph) {
                    if let mapped = pairedByOld[reachable], let index = draftIndexByNew[mapped] {
                        affectedIndices.insert(index)
                    } else if let index = draftIndexByOld[reachable] {
                        affectedIndices.insert(index)
                    }
                }
            }
            affectedIndices.remove(triggerIndex)
            for index in affectedIndices where drafts[index].state == .retained {
                guard drafts[index].new?.isStructural != true, drafts[index].old?.isStructural != true else { continue }
                let link = CausalityLink(
                    triggerID: trigger.id,
                    affectedID: drafts[index].id,
                    basis: .control,
                    explanation: "Control context changed downstream of \(trigger.new?.label ?? trigger.old?.label ?? "condition")."
                )
                linksByIndex[index, default: []].append(link)
            }
        }

        for index in drafts.indices where linksByIndex[index]?.isEmpty == false {
            drafts[index].state = .affected
            drafts[index].causality = linksByIndex[index, default: []]
        }
        return drafts.map { draft in
            FlowNodeDelta(
                id: draft.id,
                old: draft.old,
                new: draft.new,
                state: draft.state,
                confidence: draft.confidence,
                causality: draft.causality,
                noise: draft.noise
            )
        }
    }

    func applyingDataCausality(
        _ dataEdges: [DataFlowEdgeDelta],
        to nodes: [FlowNodeDelta]
    ) -> [FlowNodeDelta] {
        let indexByOld = Dictionary(uniqueKeysWithValues: nodes.enumerated().compactMap { index, node in
            node.old.map { ($0.id, index) }
        })
        let indexByNew = Dictionary(uniqueKeysWithValues: nodes.enumerated().compactMap { index, node in
            node.new.map { ($0.id, index) }
        })
        var linksByIndex: [Int: [CausalityLink]] = [:]
        for edge in dataEdges {
            let value = edge.new ?? edge.old
            guard let value else { continue }
            let targetIndex = edge.new.flatMap { indexByNew[$0.use] } ?? edge.old.flatMap { indexByOld[$0.use] }
            let triggerIndex = edge.new.flatMap { indexByNew[$0.definition] }
                ?? edge.old.flatMap { indexByOld[$0.definition] }
            guard let targetIndex, let triggerIndex, targetIndex != triggerIndex else { continue }
            let trigger = nodes[triggerIndex]
            guard edge.state != .retained || (trigger.state == .modified && trigger.noise == nil) else { continue }
            let target = nodes[targetIndex]
            guard target.state == .retained || target.state == .affected,
                  target.new?.isStructural != true,
                  target.old?.isStructural != true
            else { continue }
            linksByIndex[targetIndex, default: []].append(CausalityLink(
                triggerID: trigger.id,
                affectedID: target.id,
                basis: .data,
                explanation: edge.state == .retained
                    ? "The definition of \(value.symbol) changed."
                    : "Data dependency for \(value.symbol) changed."
            ))
        }
        return nodes.enumerated().map { index, node in
            guard let links = linksByIndex[index], !links.isEmpty else { return node }
            return FlowNodeDelta(
                id: node.id,
                old: node.old,
                new: node.new,
                state: .affected,
                confidence: node.confidence,
                causality: node.causality + links,
                noise: node.noise
            )
        }
    }

    func reachableNodes(from start: StableID, graph: ControlFlowGraph) -> Set<StableID> {
        var result: Set<StableID> = [start]
        var pending = [start]
        while let current = pending.popLast() {
            for edge in graph.outgoing(from: current) where result.insert(edge.target).inserted {
                pending.append(edge.target)
            }
        }
        return result
    }
}
