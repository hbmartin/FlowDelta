import FlowDeltaCore
import Foundation

extension MatchedFlowDeltaBuilder {
    /// Pairs each old control edge with a new edge of the same kind between the nodes its endpoints paired with.
    /// Edges that also keep their label pair first; see `EdgePairing` for the order.
    func buildEdgeDeltas(
        pairs: [NodePair],
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?
    ) -> [FlowEdgeDelta] {
        let oldToNew = Self.partners(pairs)
        let pairing = EdgePairing.pair(
            old: oldGraph?.edges ?? [],
            new: newGraph?.edges ?? [],
            oldKey: { edge in
                guard let source = oldToNew[edge.source], let target = oldToNew[edge.target] else { return nil }
                return EdgeEnds(source: source, target: target, kind: edge.kind.rawValue)
            },
            newKey: { EdgeEnds(source: $0.source, target: $0.target, kind: $0.kind.rawValue) },
            detail: \.label,
            id: \.id
        )
        var result = pairing.pairs.map { old, new in
            FlowEdgeDelta(
                id: deltaEdgeID(old: old.id, new: new.id),
                old: old,
                new: new,
                state: old.label == new.label ? .retained : .modified
            )
        }
        result += pairing.removed.map {
            FlowEdgeDelta(id: deltaEdgeID(old: $0.id, new: nil), old: $0, new: nil, state: .removed)
        }
        result += pairing.added.map {
            FlowEdgeDelta(id: deltaEdgeID(old: nil, new: $0.id), old: nil, new: $0, state: .added)
        }
        return result.sorted { $0.id < $1.id }
    }

    /// Pairs each old data edge with a new edge between the nodes its definition and use paired with. Edges that
    /// also keep their symbol, read through `renames`, pair first; see `EdgePairing` for the order. A paired edge is
    /// retained when its old symbol is renamed to its new one, as a consistently renamed local is.
    func buildDataEdgeDeltas(
        pairs: [NodePair],
        oldGraph: DataFlowGraph?,
        newGraph: DataFlowGraph?,
        renames: LocalRenameMap = .empty
    ) -> [DataFlowEdgeDelta] {
        let oldToNew = Self.partners(pairs)
        let pairing = EdgePairing.pair(
            old: oldGraph?.edges ?? [],
            new: newGraph?.edges ?? [],
            oldKey: { edge in
                guard let definition = oldToNew[edge.definition], let use = oldToNew[edge.use] else { return nil }
                return EdgeEnds(source: definition, target: use, kind: "")
            },
            newKey: { EdgeEnds(source: $0.definition, target: $0.use, kind: "") },
            oldDetail: { renames.renamed($0.symbol) },
            newDetail: { renames.key($0.symbol) },
            id: \.id
        )
        var result = pairing.pairs.map { old, new in
            DataFlowEdgeDelta(
                id: deltaDataEdgeID(old: old.id, new: new.id),
                old: old,
                new: new,
                state: renames.maps(old.symbol, to: new.symbol) ? .retained : .modified
            )
        }
        result += pairing.removed.map {
            DataFlowEdgeDelta(id: deltaDataEdgeID(old: $0.id, new: nil), old: $0, new: nil, state: .removed)
        }
        result += pairing.added.map {
            DataFlowEdgeDelta(id: deltaDataEdgeID(old: nil, new: $0.id), old: nil, new: $0, state: .added)
        }
        return result.sorted { $0.id < $1.id }
    }

    /// The new node ID each old node ID paired with. Pairs are one-to-one by ID; should a caller's pairs repeat an
    /// old ID anyway, the first pair wins.
    private static func partners(_ pairs: [NodePair]) -> [StableID: StableID] {
        Dictionary(pairs.map { ($0.old.id, $0.new.id) }) { first, _ in first }
    }
}

/// The new-graph endpoints and kind an old edge must share with the new edge it pairs with.
struct EdgeEnds: Hashable {
    let source: StableID
    let target: StableID
    let kind: String
}

/// One-to-one pairing of old and new edges that depends only on the edges, never on hashing order.
///
/// An old edge is a candidate for every new edge with its key: the new-graph endpoints its own endpoints paired
/// with, and its kind. Old edges are visited in order of their detail (a label or symbol, nil first) and then ID,
/// and each takes the first free candidate in the same order. A first pass takes only candidates with an equal
/// detail, so an edge that kept its label is never displaced by one that changed it; a second pass pairs the rest.
/// An old edge's detail can be read as the new graph would spell it, so that a renamed symbol still counts as kept.
enum EdgePairing {
    struct Result<Edge> {
        var pairs: [(old: Edge, new: Edge)] = []
        var removed: [Edge] = []
        var added: [Edge] = []
    }

    static func pair<Edge, Key: Hashable>(
        old: [Edge],
        new: [Edge],
        oldKey: (Edge) -> Key?,
        newKey: (Edge) -> Key,
        detail: (Edge) -> String?,
        id: (Edge) -> StableID
    ) -> Result<Edge> {
        pair(old: old, new: new, oldKey: oldKey, newKey: newKey, oldDetail: detail, newDetail: detail, id: id)
    }

    static func pair<Edge, Key: Hashable>(
        old: [Edge],
        new: [Edge],
        oldKey: (Edge) -> Key?,
        newKey: (Edge) -> Key,
        oldDetail: (Edge) -> String?,
        newDetail: (Edge) -> String?,
        id: (Edge) -> StableID
    ) -> Result<Edge> {
        func order(_ edges: [Edge], _ details: [String?]) -> [Int] {
            let ranks = edges.indices.map { (details[$0] == nil ? 0 : 1, details[$0] ?? "", id(edges[$0])) }
            return edges.indices.sorted { ranks[$0] < ranks[$1] }
        }
        let newDetails = new.map(newDetail)
        let oldDetails = old.map(oldDetail)
        let newOrder = order(new, newDetails)
        var candidates: [Key: [Int]] = [:]
        for index in newOrder {
            candidates[newKey(new[index]), default: []].append(index)
        }
        let oldOrder = order(old, oldDetails)
        let keys = old.map(oldKey)
        var taken = Array(repeating: false, count: new.count)
        var partner: [Int?] = Array(repeating: nil, count: old.count)
        for keepsDetail in [true, false] {
            for index in oldOrder where partner[index] == nil {
                guard let key = keys[index], let list = candidates[key] else { continue }
                let match = list.first { candidate in
                    !taken[candidate] && (!keepsDetail || newDetails[candidate] == oldDetails[index])
                }
                guard let match else { continue }
                taken[match] = true
                partner[index] = match
            }
        }
        var result = Result<Edge>()
        for index in oldOrder {
            if let match = partner[index] {
                result.pairs.append((old[index], new[match]))
            } else {
                result.removed.append(old[index])
            }
        }
        result.added = newOrder.filter { !taken[$0] }.map { new[$0] }
        return result
    }
}
