import FlowDeltaCore
import FlowDeltaMatch
import Foundation

extension NodePairing {
    /// The largest number of competing old or new nodes paired by optimal assignment; larger groups pair greedily.
    static let assignmentLimit = 64

    /// Step 1: the entry, exit and error exit pair with their counterparts.
    mutating func pairTerminals() {
        for (oldID, newID) in [
            (old.entryID, new.entryID),
            (old.exitID, new.exitID),
            (old.errorExitID, new.errorExitID)
        ] {
            install(
                old: oldID,
                new: newID,
                confidence: MatchConfidence(tier: .exactName, score: oldID == newID ? 1 : 0.95)
            )
        }
    }

    /// Step 3: nodes pair when the syntax mapping links them. Each group of nodes that compete for one another
    /// pairs so that the pairs share the most root links in total, then the most mapped syntax; equal totals
    /// prefer pairs closest in source order, then the lower ID.
    mutating func pairBySyntaxProjection(_ projection: SyntaxProjection) {
        let links = projection.links.filter { link in
            !isPaired(old: link.old) && !isPaired(new: link.new)
                && Self.canPair(old.nodes[link.old], new.nodes[link.new])
        }
        // Old node i is element i and new node j is element old.nodes.count + j of one union-find forest.
        var parent = Array(0 ..< old.nodes.count + new.nodes.count)
        func root(_ element: Int) -> Int {
            var element = element
            while parent[element] != element {
                parent[element] = parent[parent[element]]
                element = parent[element]
            }
            return element
        }
        for link in links {
            let (oldRoot, newRoot) = (root(link.old), root(old.nodes.count + link.new))
            parent[max(oldRoot, newRoot)] = min(oldRoot, newRoot)
        }
        let components = Dictionary(grouping: links) { root($0.old) }
        for (_, component) in components.sorted(by: { $0.key < $1.key }) {
            for link in Self.heaviestPairs(component, projection: projection) {
                let score = projection.scores[link] ?? 0.5
                install(old: link.old, new: link.new, confidence: MatchConfidence(tier: .gumTree, score: score))
            }
        }
    }

    /// Step 4: nodes with equal IDs pair, unless the syntax mapping links either to another node, or, for
    /// synthesized nodes, maps either's owning statement to another statement.
    mutating func pairByEqualIDs(_ projection: SyntaxProjection, syntaxMap: SyntaxMap) {
        for (index, node) in old.nodes.enumerated() where !isPaired(old: index) {
            guard let match = newIndexByID[node.id], !isPaired(new: match) else { continue }
            let candidate = new.nodes[match]
            guard Self.canPair(node, candidate),
                  !projection.contradicts(old: index, new: match),
                  !syntaxMap.contradicts(old: node.synthesis?.ownerSyntaxID, new: candidate.synthesis?.ownerSyntaxID)
            else { continue }
            install(old: index, new: match, confidence: MatchConfidence(tier: .exactName, score: 1))
        }
    }

    /// Step 6: statement nodes of the same kind and label pair when each is the only unpaired node with that kind
    /// and label on its side. Synthesized nodes pair only by their role and owner, never by label.
    mutating func pairByUniqueLabels() {
        struct Key: Hashable {
            let kind: FlowNodeKind
            let label: String
        }
        func groups(_ graph: ControlFlowGraph, isPaired: (Int) -> Bool) -> [Key: [Int]] {
            var result: [Key: [Int]] = [:]
            for (index, node) in graph.nodes.enumerated() where !isPaired(index) && node.synthesis == nil {
                result[Key(kind: node.kind, label: node.label), default: []].append(index)
            }
            return result
        }
        let oldGroups = groups(old) { isPaired(old: $0) }
        let newGroups = groups(new) { isPaired(new: $0) }
        for (key, members) in oldGroups.sorted(by: { $0.value[0] < $1.value[0] }) {
            guard members.count == 1, let matches = newGroups[key], matches.count == 1 else { continue }
            install(old: members[0], new: matches[0], confidence: MatchConfidence(tier: .fuzzyTokens, score: 0.8))
        }
    }

    /// The pairs of one group of competing links with the most root links in total, then the most mapped syntax.
    private static func heaviestPairs(
        _ links: [SyntaxProjection.Link],
        projection: SyntaxProjection
    ) -> [SyntaxProjection.Link] {
        guard links.count > 1 else { return links }
        let rows = Set(links.map(\.old)).sorted()
        let columns = Set(links.map(\.new)).sorted()
        let allowed = Set(links)
        // One root link outweighs all the syntax the group's links share.
        let scale = 1 + links.reduce(0) { $0 + (projection.weights[$1] ?? 0) }
        let matrix = rows.map { row in
            columns.map { column -> Int? in
                let link = SyntaxProjection.Link(old: row, new: column)
                guard allowed.contains(link), let weight = projection.weights[link] else { return nil }
                return (projection.rootLinks[link] ?? 0) * scale + weight
            }
        }
        let solved = rows.count <= assignmentLimit && columns.count <= assignmentLimit
            ? OptimalAssignment.maximumWeightPairs(matrix)
            : greedyPairs(matrix)
        return solved.map { SyntaxProjection.Link(old: rows[$0.row], new: columns[$0.column]) }
    }

    /// Pairs heaviest first, the lower row and then column winning a tie.
    private static func greedyPairs(_ weights: [[Int?]]) -> [(row: Int, column: Int)] {
        var cells: [(row: Int, column: Int, weight: Int)] = []
        for (row, values) in weights.enumerated() {
            for (column, weight) in values.enumerated() {
                if let weight, weight > 0 {
                    cells.append((row, column, weight))
                }
            }
        }
        cells.sort { ($1.weight, $0.row, $0.column) < ($0.weight, $1.row, $1.column) }
        var usedRows = Set<Int>()
        var usedColumns = Set<Int>()
        var result: [(row: Int, column: Int)] = []
        for cell in cells where !usedRows.contains(cell.row) && !usedColumns.contains(cell.column) {
            usedRows.insert(cell.row)
            usedColumns.insert(cell.column)
            result.append((cell.row, cell.column))
        }
        return result
    }
}

/// A GumTree syntax mapping, looked up from either side.
struct SyntaxMap {
    let byOld: [StableID: SyntaxMapping]
    let byNew: [StableID: SyntaxMapping]

    init(_ mappings: [SyntaxMapping]) {
        // GumTree maps one-to-one; should a mapping repeat an ID anyway, the lower counterpart wins.
        byOld = Dictionary(mappings.map { ($0.oldID, $0) }) { $0.newID <= $1.newID ? $0 : $1 }
        byNew = Dictionary(mappings.map { ($0.newID, $0) }) { $0.oldID <= $1.oldID ? $0 : $1 }
    }

    /// Whether the mapping sends the old syntax node elsewhere than the new one, or another old node to the new one.
    func contradicts(old: StableID?, new: StableID?) -> Bool {
        guard let old, let new else { return false }
        if let mapped = byOld[old]?.newID, mapped != new {
            return true
        }
        if let source = byNew[new]?.oldID, source != old {
            return true
        }
        return false
    }
}
