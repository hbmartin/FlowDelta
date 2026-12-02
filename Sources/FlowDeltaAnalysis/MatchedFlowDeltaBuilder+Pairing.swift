import FlowDeltaCore
import FlowDeltaParse
import Foundation

extension MatchedFlowDeltaBuilder {
    /// Pairs old and new flow nodes one-to-one, by a ladder of steps. Each step pairs only nodes that the earlier
    /// steps left unpaired, so stronger evidence always wins:
    ///
    /// 1. The entry, exit and error exit pair with their counterparts.
    /// 2. Statements that a rearranged statement list proves moved pair (`reorderedStatementPairs`).
    /// 3. Nodes that the GumTree syntax mapping links pair, counting every syntax node below each node's roots, such
    ///    as a header's subexpressions (`SyntaxOwnership`, `SyntaxProjection`). Nodes sharing their roots, kind and
    ///    role, such as the copies of a `defer` body, link as one class. Competing classes resolve by optimal
    ///    assignment: first on mappings between the classes' own roots, then on the amount of mapped syntax; the
    ///    nodes of two paired classes pair by ID, then through paired predecessors, then in source order.
    /// 4. Nodes with equal IDs pair, unless a link step 3 could act on joins either to another node (or, for
    ///    synthesized nodes, the mapping maps either owner to another statement).
    /// 5. Decision nodes pair when the statements they head map. Synthesized (structural) nodes pair when their
    ///    roles are equal and their owning statements map, or else when the owners' own header nodes paired and the
    ///    mapping maps neither owner elsewhere.
    /// 6. Statement nodes pair by label when each is the only unpaired node of its kind and label on its side.
    ///
    /// The result depends only on the graphs, the entity bodies and the mapping, never on hashing order.
    func nodePairs(
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        editScript: EditScript?,
        change: EntityChange,
        noise: FlowNoiseClassifier
    ) -> [NodePair] {
        guard let oldGraph, let newGraph else { return [] }
        let mappings = editScript?.mappings ?? []
        let syntaxMap = SyntaxMap(mappings)
        var pairing = NodePairing(old: oldGraph, new: newGraph)
        pairing.pairTerminals()
        let reordered = reorderedStatementPairs(
            oldGraph: oldGraph, newGraph: newGraph, change: change, noise: noise, syntaxMap: syntaxMap.byOld
        )
        for (old, new) in reordered.sorted(by: { ($0.0.sourceOrder, $0.0.id) < ($1.0.sourceOrder, $1.0.id) }) {
            pairing.install(old: old.id, new: new.id, confidence: MatchConfidence(tier: .structuralHash, score: 1))
        }
        let oldOwnership = SyntaxOwnership(graph: oldGraph, body: change.old?.body)
        let newOwnership = SyntaxOwnership(graph: newGraph, body: change.new?.body)
        let projection = SyntaxProjection(mappings: mappings, old: oldOwnership, new: newOwnership)
        let candidates = pairing.pairBySyntaxProjection(projection)
        pairing.pairByEqualIDs(candidates, syntaxMap: syntaxMap)
        pairing.pairStructuralNodes(syntaxMap: syntaxMap, oldOwnership: oldOwnership, newOwnership: newOwnership)
        pairing.pairByUniqueLabels()
        return pairing.pairs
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
