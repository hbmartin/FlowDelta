import FlowDeltaCore
import Foundation

extension NodePairing {
    /// The kinds of node that can head a compound statement: a condition, a switch case or a catch clause.
    private static let headerKinds: Set<FlowNodeKind> = [.condition, .switchCase, .catchBlock]

    private struct StructuralKey: Hashable {
        let role: String
        /// A new-side syntax ID or flow node ID that both sides must agree on.
        let anchor: StableID
    }

    /// Step 5: nodes a builder synthesized for a compound statement, such as a loop's exit or a switch's join,
    /// pair when they play the same role for corresponding statements: the syntax mapping maps the old owner to
    /// the new one, or else the owners' header (decision) nodes are already paired. When several nodes share a
    /// role and an owner, they pair in source order.
    mutating func pairStructuralNodes(
        syntaxMap: SyntaxMap,
        oldOwnership: SyntaxOwnership,
        newOwnership: SyntaxOwnership
    ) {
        let oldOwners = Set(old.nodes.compactMap(\.synthesis?.ownerSyntaxID))
        let newOwners = Set(new.nodes.compactMap(\.synthesis?.ownerSyntaxID))
        guard !oldOwners.isEmpty, !newOwners.isEmpty else { return }
        pairStructuralNodes(
            newAnchors: Dictionary(uniqueKeysWithValues: newOwners.map { ($0, $0) }),
            oldAnchors: Dictionary(uniqueKeysWithValues: oldOwners.compactMap { owner in
                syntaxMap.byOld[owner].map { (owner, ($0.newID, $0.confidence)) }
            })
        )
        let oldHeaders = Self.headers(in: old, ownership: oldOwnership)
        let newHeaders = Self.headers(in: new, ownership: newOwnership)
        pairStructuralNodes(
            newAnchors: newHeaders.mapValues { new.nodes[$0].id },
            oldAnchors: oldHeaders.compactMapValues { header in
                guard let partner = newByOld[header] else { return nil }
                let confidence = confidence(ofOld: header) ?? MatchConfidence(tier: .gumTree, score: 0.5)
                return (new.nodes[partner].id, confidence)
            }
        )
    }

    /// Pairs unpaired synthesized nodes whose role and anchor agree. `newAnchors` holds each new owner's anchor and
    /// `oldAnchors` the anchor each old owner corresponds to, with the confidence of that correspondence.
    private mutating func pairStructuralNodes(
        newAnchors: [StableID: StableID],
        oldAnchors: [StableID: (anchor: StableID, confidence: MatchConfidence)]
    ) {
        var candidates: [StructuralKey: [Int]] = [:]
        for (index, node) in new.nodes.enumerated() where !isPaired(new: index) {
            guard let synthesis = node.synthesis, let anchor = newAnchors[synthesis.ownerSyntaxID] else { continue }
            candidates[StructuralKey(role: synthesis.role, anchor: anchor), default: []].append(index)
        }
        guard !candidates.isEmpty else { return }
        for (index, node) in old.nodes.enumerated() where !isPaired(old: index) {
            guard let synthesis = node.synthesis,
                  let (anchor, confidence) = oldAnchors[synthesis.ownerSyntaxID],
                  let match = candidates[StructuralKey(role: synthesis.role, anchor: anchor)]?.first(where: {
                      !isPaired(new: $0) && Self.canPair(node, new.nodes[$0])
                  })
            else { continue }
            install(old: index, new: match, confidence: confidence)
        }
    }

    /// The header node of each compound statement that owns a synthesized node, by the statement's syntax ID: the
    /// condition, switch case or catch clause node whose syntax lies closest below the statement, the earlier node
    /// in source order winning a tie.
    private static func headers(in graph: ControlFlowGraph, ownership: SyntaxOwnership) -> [StableID: Int] {
        let owners = Set(graph.nodes.compactMap(\.synthesis?.ownerSyntaxID))
        guard !owners.isEmpty else { return [:] }
        var best: [StableID: (distance: Int, index: Int)] = [:]
        for (index, node) in graph.nodes.enumerated() where headerKinds.contains(node.kind) && !node.isStructural {
            for root in node.syntaxIDs {
                var current: StableID? = root
                var distance = 0
                while let id = current {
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
}
