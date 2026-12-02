import FlowDeltaCore
import FlowDeltaParse
import Foundation

extension MatchedFlowDeltaBuilder {
    func nodePairs(
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        editScript: EditScript?,
        change: EntityChange,
        noise: FlowNoiseClassifier
    ) -> [NodePair] {
        guard let oldGraph, let newGraph else { return [] }
        let oldByID = Dictionary(uniqueKeysWithValues: oldGraph.nodes.map { ($0.id, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: newGraph.nodes.map { ($0.id, $0) })
        let syntaxMap = Dictionary(uniqueKeysWithValues: (editScript?.mappings ?? []).map { ($0.oldID, $0) })
        let reordered = reorderedStatementPairs(
            oldGraph: oldGraph, newGraph: newGraph, change: change, noise: noise, syntaxMap: syntaxMap
        )
        var oldToNew = Dictionary(uniqueKeysWithValues: reordered.map { ($0.0.id, $0.1.id) })
        var usedNew = Set(oldToNew.values)
        var pairConfidence = Dictionary(uniqueKeysWithValues: reordered.map {
            ($0.0.id, MatchConfidence(tier: .structuralHash, score: 1))
        })

        func install(_ oldID: StableID, _ newID: StableID) {
            guard oldToNew[oldID] == nil, usedNew.insert(newID).inserted else { return }
            oldToNew[oldID] = newID
        }

        for (oldID, newID) in [
            (oldGraph.entryID, newGraph.entryID),
            (oldGraph.exitID, newGraph.exitID),
            (oldGraph.errorExitID, newGraph.errorExitID)
        ] {
            install(oldID, newID)
        }
        for old in oldGraph.nodes where newByID[old.id] != nil {
            install(old.id, old.id)
        }

        var candidates: [(FlowNode, FlowNode, Int, Double)] = []
        for old in oldGraph.nodes where oldToNew[old.id] == nil {
            let projected = old.syntaxIDs.compactMap { syntaxMap[$0] }
            let projectedIDs = Set(projected.map(\.newID))
            for new in newGraph.nodes where !usedNew.contains(new.id) && old.kind == new.kind {
                let overlap = new.syntaxIDs.count { projectedIDs.contains($0) }
                guard overlap > 0 else { continue }
                let score = projected
                    .filter { new.syntaxIDs.contains($0.newID) }
                    .map(\.confidence.score)
                    .max() ?? 0.5
                candidates.append((old, new, overlap, score))
            }
        }
        candidates.sort {
            if $0.2 != $1.2 {
                return $0.2 > $1.2
            }
            if $0.3 != $1.3 {
                return $0.3 > $1.3
            }
            return ($0.0.sourceOrder, $0.1.sourceOrder, $0.0.id, $0.1.id)
                < ($1.0.sourceOrder, $1.1.sourceOrder, $1.0.id, $1.1.id)
        }
        for (old, new, _, score) in candidates where oldToNew[old.id] == nil && !usedNew.contains(new.id) {
            install(old.id, new.id)
            pairConfidence[old.id] = MatchConfidence(tier: .gumTree, score: score)
        }

        let unmatchedOld = oldGraph.nodes.filter { oldToNew[$0.id] == nil }
        let unmatchedNew = newGraph.nodes.filter { !usedNew.contains($0.id) }
        for old in unmatchedOld {
            let matches = unmatchedNew.filter {
                !usedNew.contains($0.id) && $0.kind == old.kind && $0.label == old.label
            }
            guard matches.count == 1, let new = matches.first else { continue }
            install(old.id, new.id)
            pairConfidence[old.id] = MatchConfidence(tier: .fuzzyTokens, score: 0.8)
        }

        return oldToNew.compactMap { oldID, newID in
            guard let old = oldByID[oldID], let new = newByID[newID] else { return nil }
            let confidence = pairConfidence[oldID]
                ?? MatchConfidence(tier: .exactName, score: oldID == newID ? 1 : 0.95)
            return NodePair(old: old, new: new, confidence: confidence)
        }.sorted { ($0.old.sourceOrder, $0.new.sourceOrder) < ($1.old.sourceOrder, $1.new.sourceOrder) }
    }

    private struct StatementIdentity: Hashable {
        let list: StableID
        let syntax: FlowNoiseClassifier.NodeSyntax
    }

    /// A positional syntax ID can survive on the wrong statement after a move. Prefer uniquely identified
    /// statements in a corresponding list when their own order proves that the list was rearranged.
    func reorderedStatementPairs(
        oldGraph: ControlFlowGraph,
        newGraph: ControlFlowGraph,
        change: EntityChange,
        noise: FlowNoiseClassifier,
        syntaxMap: [StableID: SyntaxMapping]
    ) -> [(FlowNode, FlowNode)] {
        guard let old = change.old, let new = change.new, let language = SourceLanguage(path: new.path) else {
            return []
        }
        let lists = LanguageProfile.profile(for: language).statementContainers
        func statements(
            in root: SyntaxNode, graph: ControlFlowGraph, onTarget: Bool
        ) -> [StatementIdentity: [FlowNode]] {
            var parentByStatement: [StableID: StableID] = [:]
            for list in root.descendants where lists.contains(list.kind) {
                guard let id = onTarget ? list.id : syntaxMap[list.id]?.newID else { continue }
                for child in list.children {
                    parentByStatement[child.id] = id
                }
            }
            return Dictionary(grouping: graph.nodes.compactMap { node -> (StatementIdentity, FlowNode)? in
                guard node.syntaxIDs.count == 1, let syntax = node.syntaxIDs.first,
                      let list = parentByStatement[syntax], let identity = noise.statementIdentity(
                          of: node,
                          onTarget: onTarget
                      )
                else { return nil }
                return (StatementIdentity(list: list, syntax: identity), node)
            }, by: \.0).mapValues { $0.map(\.1) }
        }
        let before = statements(in: old.body, graph: oldGraph, onTarget: false)
        let after = statements(in: new.body, graph: newGraph, onTarget: true)
        let pairs = before.compactMap { key, matches -> (StableID, FlowNode, FlowNode)? in
            guard matches.count == 1, let old = matches.first, let peers = after[key],
                  peers.count == 1, let new = peers.first
            else { return nil }
            return (key.list, old, new)
        }
        return Dictionary(grouping: pairs, by: \.0).values.flatMap { list -> [(FlowNode, FlowNode)] in
            let sorted = list.sorted { $0.1.sourceOrder < $1.1.sourceOrder }
            let newOrder = sorted.map(\.2.sourceOrder)
            guard newOrder != newOrder.sorted() else { return [] }
            return sorted.map { ($0.1, $0.2) }
        }
    }
}
