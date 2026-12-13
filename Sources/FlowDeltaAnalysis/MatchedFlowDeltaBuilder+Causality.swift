import FlowDeltaCore
import Foundation

extension MatchedFlowDeltaBuilder {
    func buildNodeDeltas(
        pairs: [NodePair],
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        noise: FlowNoiseClassifier,
        analyses: DeltaGraphAnalyses,
        rewrites: FlowRewriteClassifier? = nil,
        reorderedClauses: Set<StableID> = []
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
        for index in drafts.indices {
            if let id = drafts[index].new?.id, reorderedClauses.contains(id) {
                drafts[index].state = .modified
                drafts[index].noise = nil
            }
        }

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

    /// Marks the retained statements whose inputs changed, through each data edge that `carriesChange` accepts. Each
    /// link names its symbol and how the dependency changed.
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
            guard Self.carriesChange(edge, from: trigger) else { continue }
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

    /// The node deltas with the definitions each makes that a later definition replaces before any use reads them,
    /// read from the kills of the new data-flow graph, or of the old one for a removed node.
    ///
    /// A node's definition of a symbol is overwritten when some definition kills it and no data edge carries it to a
    /// use; its `overwrittenBy` names the node deltas of the killers. A node with no such definition keeps nil, as
    /// does every node when the data-flow graph recorded no kills.
    func applyingOverwrittenDefinitions(
        old oldGraph: DataFlowGraph?,
        new newGraph: DataFlowGraph?,
        to nodes: [FlowNodeDelta]
    ) -> [FlowNodeDelta] {
        let newOverwritten = Self.overwrittenDefinitions(in: newGraph)
        let oldOverwritten = Self.overwrittenDefinitions(in: oldGraph)
        guard !newOverwritten.isEmpty || !oldOverwritten.isEmpty else { return nodes }
        var deltaByNew: [StableID: StableID] = [:]
        var deltaByOld: [StableID: StableID] = [:]
        for node in nodes {
            if let new = node.new {
                deltaByNew[new.id] = deltaByNew[new.id] ?? node.id
            }
            if let old = node.old {
                deltaByOld[old.id] = deltaByOld[old.id] ?? node.id
            }
        }
        return nodes.map { node in
            let found = node.new.map { (newOverwritten[$0.id], deltaByNew) }
                ?? node.old.map { (oldOverwritten[$0.id], deltaByOld) }
            guard let (killersBySymbol, deltaIDs) = found, let killersBySymbol else { return node }
            let definitions = killersBySymbol.map { symbol, killers in
                OverwrittenDefinition(symbol: symbol, overwrittenBy: killers.map { deltaIDs[$0] ?? $0 })
            }
            return FlowNodeDelta(
                id: node.id,
                old: node.old,
                new: node.new,
                state: node.state,
                confidence: node.confidence,
                causality: node.causality,
                noise: node.noise,
                overwrittenDefinitions: definitions
            )
        }
    }

    /// For each defining node, the killers of each symbol it defines that no use reads.
    static func overwrittenDefinitions(in graph: DataFlowGraph?) -> [StableID: [String: [StableID]]] {
        guard let graph, let kills = graph.kills, !kills.isEmpty else { return [:] }
        let read = Set(graph.edges.map { SymbolDefinition(node: $0.definition, symbol: $0.symbol) })
        var result: [StableID: [String: [StableID]]] = [:]
        for kill in kills where !read.contains(SymbolDefinition(node: kill.definition, symbol: kill.symbol)) {
            result[kill.definition, default: [:]][kill.symbol, default: []].append(kill.killer)
        }
        return result
    }

    /// Whether a data edge carries a change from its definition to its use. A retained edge does when its definition
    /// was modified without noise. An added, removed or modified edge does unless its definition is a rewrite: then
    /// the rewrite itself explains the edge, as an inlined or extracted local reroutes the values it carried (its use
    /// is a rewrite too, and never affected). Formatting or other cosmetic noise on the definition explains no edge:
    /// such an edge appeared or went because of a change elsewhere, such as a definition that no longer replaces it.
    static func carriesChange(_ edge: DataFlowEdgeDelta, from definition: FlowNodeDelta) -> Bool {
        switch edge.state {
        case .retained, .affected:
            definition.state == .modified && definition.noise == nil
        case .added, .removed, .modified:
            definition.noise != .rewrite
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

/// A symbol defined at a node.
private struct SymbolDefinition: Hashable {
    let node: StableID
    let symbol: String
}
