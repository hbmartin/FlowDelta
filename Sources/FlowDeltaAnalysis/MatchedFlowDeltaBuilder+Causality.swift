import FlowDeltaCore
import Foundation

extension MatchedFlowDeltaBuilder {
    func buildNodeDeltas(
        pairs: [NodePair],
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        noise: FlowNoiseClassifier,
        analyses: DeltaGraphAnalyses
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

        applyControlCausality(to: &drafts, analyses: analyses)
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

    /// Marks the retained drafts that a change of control affects; see `ControlCausality`.
    func applyControlCausality(to drafts: inout [NodeDraft], analyses: DeltaGraphAnalyses) {
        for (index, links) in ControlCausality(drafts: drafts, analyses: analyses).links() {
            drafts[index].state = .affected
            drafts[index].causality = links
        }
    }

    /// Marks the retained statements whose inputs changed. A use is affected through each data edge that was added,
    /// removed or changed its symbol, and through each retained edge whose definition was modified; a definition
    /// whose change is noise affects nothing. Each link names its symbol and how the dependency changed.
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
            guard trigger.noise == nil, edge.state != .retained || trigger.state == .modified else { continue }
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
                    : "Data dependency for \(value.symbol) changed.",
                symbol: value.symbol,
                mechanism: Self.dataMechanism(of: edge.state)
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
                noise: node.noise,
                overwrittenDefinitions: node.overwrittenDefinitions
            )
        }
    }

    /// How a data edge in `state` changes the dependency it carries.
    static func dataMechanism(of state: DeltaState) -> CausalityMechanism {
        switch state {
        case .added: .dependencyAdded
        case .removed: .dependencyRemoved
        case .modified: .dependencyChanged
        case .retained, .affected: .definitionChanged
        }
    }
}
