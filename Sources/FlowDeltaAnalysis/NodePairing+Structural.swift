import FlowDeltaCore
import Foundation

extension NodePairing {
    /// The kinds of node that can head a compound statement: a condition, a switch case or a catch clause.
    private static let headerKinds: Set<FlowNodeKind> = [.condition, .switchCase, .catchBlock]
    /// How far below a statement without a recorded region its header's syntax may lie: the statement itself or a
    /// direct child, such as a loop rooted at the whole loop or an `if` rooted at its condition. A statement nested
    /// in a block lies deeper, so a `do` block never borrows the header of an `if` inside it.
    private static let headerDepth = 1

    private struct StructuralKey: Hashable {
        let role: String
        /// A new-side syntax ID or flow node ID that both sides must agree on.
        let anchor: StableID
    }

    /// Step 5: nodes that stand for a compound statement rather than syntax of their own pair through the
    /// statement. First a decision node the earlier steps left unpaired pairs with the decision of the statement
    /// the syntax mapping maps its statement to (`pairDecisionsByStatement`). Then nodes a builder synthesized for a
    /// compound statement, such as a loop's exit or a switch's join, pair when they play the same role for
    /// corresponding statements: the syntax mapping maps the old owner to the new one, or else the owners' header
    /// (decision) nodes are already paired and the mapping maps neither owner elsewhere. When several nodes share a
    /// role and an owner, they pair in source order.
    mutating func pairStructuralNodes(
        syntaxMap: SyntaxMap,
        oldOwnership: SyntaxOwnership,
        newOwnership: SyntaxOwnership
    ) {
        pairDecisionsByStatement(syntaxMap: syntaxMap, oldOwnership: oldOwnership, newOwnership: newOwnership)
        let oldOwners = Set(old.nodes.compactMap(\.synthesis?.ownerSyntaxID))
        let newOwners = Set(new.nodes.compactMap(\.synthesis?.ownerSyntaxID))
        guard !oldOwners.isEmpty, !newOwners.isEmpty else { return }
        pairStructuralNodes(
            newAnchors: Dictionary(uniqueKeysWithValues: newOwners.map { ($0, $0) }),
            oldAnchors: Dictionary(uniqueKeysWithValues: oldOwners.compactMap { owner in
                syntaxMap.byOld[owner].map { (owner, ($0.newID, $0.confidence)) }
            }),
            syntaxMap: syntaxMap
        )
        let oldHeaders = Self.headers(in: old, ownership: oldOwnership)
        let newHeaders = Self.headers(in: new, ownership: newOwnership)
        pairStructuralNodes(
            newAnchors: newHeaders.mapValues { new.nodes[$0].id },
            oldAnchors: oldHeaders.compactMapValues { header in
                guard let partner = newByOld[header] else { return nil }
                let confidence = confidence(ofOld: header) ?? MatchConfidence(tier: .gumTree, score: 0.5)
                return (new.nodes[partner].id, confidence)
            },
            syntaxMap: syntaxMap
        )
    }

    /// Pairs unpaired synthesized nodes whose role and anchor agree, unless the syntax mapping maps either owner
    /// to some other statement. `newAnchors` holds each new owner's anchor and `oldAnchors` the anchor each old
    /// owner corresponds to, with the confidence of that correspondence.
    private mutating func pairStructuralNodes(
        newAnchors: [StableID: StableID],
        oldAnchors: [StableID: (anchor: StableID, confidence: MatchConfidence)],
        syntaxMap: SyntaxMap
    ) {
        var candidates: [StructuralKey: [Int]] = [:]
        for (index, node) in new.nodes.enumerated() where !isTaken(new: index) {
            guard let synthesis = node.synthesis, let anchor = newAnchors[synthesis.ownerSyntaxID] else { continue }
            candidates[StructuralKey(role: synthesis.role, anchor: anchor), default: []].append(index)
        }
        guard !candidates.isEmpty else { return }
        for (index, node) in old.nodes.enumerated() where !isTaken(old: index) {
            guard let synthesis = node.synthesis,
                  let (anchor, confidence) = oldAnchors[synthesis.ownerSyntaxID],
                  let match = candidates[StructuralKey(role: synthesis.role, anchor: anchor)]?.first(where: {
                      !isTaken(new: $0) && Self.canPair(node, new.nodes[$0])
                          && !syntaxMap.contradicts(
                              old: synthesis.ownerSyntaxID,
                              new: new.nodes[$0].synthesis?.ownerSyntaxID
                          )
                  })
            else { continue }
            install(old: index, new: match, confidence: confidence)
        }
    }

    /// The header node of each compound statement that owns a synthesized node, by the statement's syntax ID.
    ///
    /// A statement with a recorded region is headed by the region's entry, when that entry is one of the
    /// statement's own synthesized nodes, or a decision node that no smaller region also enters through (a `do`
    /// block entered through a nested `if` has no header of its own). A statement without a region is headed by
    /// the decision node whose syntax lies closest below it, within `headerDepth`, the earlier node winning a tie.
    /// A statement with neither has no header.
    private static func headers(in graph: ControlFlowGraph, ownership: SyntaxOwnership) -> [StableID: Int] {
        let owners = Set(graph.nodes.compactMap(\.synthesis?.ownerSyntaxID))
        guard !owners.isEmpty else { return [:] }
        var result = closestHeaders(in: graph, owners: owners, ownership: ownership)
        let regions = graph.regions ?? []
        let indexByID = Dictionary(graph.nodes.enumerated().map { ($1.id, $0) }) { first, _ in first }
        let smallestByEntry = Dictionary(regions.map { ($0.entryID, $0.nodeIDs.count) }, uniquingKeysWith: min)
        for region in regions where owners.contains(region.ownerSyntaxID) {
            result[region.ownerSyntaxID] = nil
        }
        for region in regions where owners.contains(region.ownerSyntaxID) {
            guard let index = indexByID[region.entryID] else { continue }
            let entry = graph.nodes[index]
            let isOwn = entry.synthesis?.ownerSyntaxID == region.ownerSyntaxID
            let isDecision = headerKinds.contains(entry.kind) && !entry.isStructural
                && smallestByEntry[region.entryID] == region.nodeIDs.count
            if isOwn || isDecision {
                result[region.ownerSyntaxID] = min(result[region.ownerSyntaxID] ?? index, index)
            }
        }
        return result
    }

    /// The decision node whose syntax lies closest below each owner, within `headerDepth`.
    private static func closestHeaders(
        in graph: ControlFlowGraph,
        owners: Set<StableID>,
        ownership: SyntaxOwnership
    ) -> [StableID: Int] {
        var best: [StableID: (distance: Int, index: Int)] = [:]
        for (index, node) in graph.nodes.enumerated() where headerKinds.contains(node.kind) && !node.isStructural {
            for root in node.syntaxIDs {
                var current: StableID? = root
                var distance = 0
                while let id = current, distance <= headerDepth {
                    if owners.contains(id), (distance, index) < (best[id]?.distance ?? .max, best[id]?.index ?? .max) {
                        best[id] = (distance, index)
                    }
                    current = ownership.parents[id]
                    distance += 1
                }
            }
        }
        return best.mapValues(\.index)
    }

    /// Pairs each unpaired decision node with the unpaired decision of the statement the syntax mapping maps its
    /// statement to, one-to-one. A header can change shape while its statement maps: Swift's `switch x` →
    /// `switch (x)` wraps the subject in a tuple that GumTree maps nothing into, so no syntax links the two
    /// decisions, and their IDs and labels differ.
    private mutating func pairDecisionsByStatement(
        syntaxMap: SyntaxMap,
        oldOwnership: SyntaxOwnership,
        newOwnership: SyntaxOwnership
    ) {
        let oldDecisions = Self.decisions(in: old, ownership: oldOwnership)
        guard !oldDecisions.isEmpty else { return }
        let newDecisions = Self.decisions(in: new, ownership: newOwnership)
        for (statement, oldIndex) in oldDecisions.sorted(by: { $0.value < $1.value }) where !isTaken(old: oldIndex) {
            guard let mapping = syntaxMap.byOld[statement], syntaxMap.byNew[mapping.newID]?.oldID == statement,
                  let newIndex = newDecisions[mapping.newID], !isTaken(new: newIndex),
                  Self.canPair(old.nodes[oldIndex], new.nodes[newIndex])
            else { continue }
            install(old: oldIndex, new: newIndex, confidence: mapping.confidence)
        }
    }

    /// The decision node each statement or clause heads, by its syntax ID, where exactly one does. A decision
    /// heads the owner of the smallest recorded region it enters, such as an `if`, loop or `switch`. Otherwise a
    /// case or catch node, or any decision in a graph without regions, heads the one syntax node that directly
    /// contains all of its outermost roots, such as its case clause.
    private static func decisions(in graph: ControlFlowGraph, ownership: SyntaxOwnership) -> [StableID: Int] {
        let entered = regionDecisions(in: graph)
        var byStatement: [StableID: [Int]] = [:]
        for (index, node) in graph.nodes.enumerated() where headerKinds.contains(node.kind) && !node.isStructural {
            let statement = entered[index] ?? (node.kind != .condition || graph.regions == nil
                ? enclosingSyntax(of: node.syntaxIDs, ownership: ownership)
                : nil)
            if let statement {
                byStatement[statement, default: []].append(index)
            }
        }
        return byStatement.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    /// The owner of the smallest region each decision node enters, by node index; a node that two regions of that
    /// size enter has none.
    private static func regionDecisions(in graph: ControlFlowGraph) -> [Int: StableID] {
        guard let regions = graph.regions, !regions.isEmpty else { return [:] }
        let indexByID = Dictionary(graph.nodes.enumerated().map { ($1.id, $0) }) { first, _ in first }
        let smallestByEntry = Dictionary(regions.map { ($0.entryID, $0.nodeIDs.count) }, uniquingKeysWith: min)
        var result: [Int: StableID] = [:]
        var ambiguous: Set<Int> = []
        for region in regions where smallestByEntry[region.entryID] == region.nodeIDs.count {
            guard let index = indexByID[region.entryID],
                  headerKinds.contains(graph.nodes[index].kind), !graph.nodes[index].isStructural
            else { continue }
            if result[index] == nil {
                result[index] = region.ownerSyntaxID
            } else {
                ambiguous.insert(index)
            }
        }
        for index in ambiguous {
            result[index] = nil
        }
        return result
    }

    /// The one syntax node that is the parent of every outermost root, or nil when there is none.
    private static func enclosingSyntax(of roots: [StableID], ownership: SyntaxOwnership) -> StableID? {
        let rootSet = Set(roots)
        var enclosing: StableID?
        for root in rootSet {
            guard let parent = ownership.parents[root] else { return nil }
            guard !rootSet.contains(parent) else { continue }
            guard enclosing == nil || enclosing == parent else { return nil }
            enclosing = parent
        }
        return enclosing
    }
}
