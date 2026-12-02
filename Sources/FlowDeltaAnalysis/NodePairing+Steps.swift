import FlowDeltaCore
import FlowDeltaMatch
import Foundation

extension NodePairing {
    /// The largest number of competing old or new classes paired by optimal assignment; larger groups pair greedily.
    static let assignmentLimit = 64
    /// The largest source-order distance the tie-break tells apart.
    private static let distanceCap = 1 << 20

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

    /// Step 3: nodes pair when the syntax mapping links their root classes (`SyntaxProjection`). Each group of
    /// classes that compete for one another pairs by `heaviestPairs`, and the nodes of two paired classes pair by
    /// `pairMembers`. Classes left with unpaired nodes compete again until no linked pair of classes has an unpaired
    /// node on both sides. Returns the links that step 4 counts as evidence.
    mutating func pairBySyntaxProjection(_ projection: SyntaxProjection) -> ProjectionCandidates {
        let considered = projection.links.filter { link in
            isOpen(link, projection: projection)
                && Self.canPair(
                    old.nodes[projection.old.members[link.old][0]],
                    new.nodes[projection.new.members[link.new][0]]
                )
        }
        var open = considered
        while !open.isEmpty {
            let pairs = Self.groups(open, oldClassCount: projection.old.members.count).flatMap { group in
                heaviestPairs(group, projection: projection)
            }
            // Pairs of single nodes go first, so that copies can follow the exits they were made for.
            let ordered = pairs.map { link in
                let isSingle = openMembers(old: link.old, projection).count == 1
                    && openMembers(new: link.new, projection).count == 1
                return (rank: isSingle ? 0 : 1, link: link)
            }.sorted { ($0.rank, $0.link) < ($1.rank, $1.link) }
            for (_, link) in ordered {
                pairMembers(
                    old: openMembers(old: link.old, projection),
                    new: openMembers(new: link.new, projection),
                    confidence: MatchConfidence(tier: .gumTree, score: projection.scores[link] ?? 0.5)
                )
            }
            open = open.filter { isOpen($0, projection: projection) }
        }
        return ProjectionCandidates(considered, old: projection.old, new: projection.new)
    }

    /// Step 4: nodes with equal IDs pair, unless a link projection could act on joins either's class to another
    /// class, or, for synthesized nodes, the syntax mapping maps either's owning statement to another statement.
    mutating func pairByEqualIDs(_ candidates: ProjectionCandidates, syntaxMap: SyntaxMap) {
        for (index, node) in old.nodes.enumerated() where !isTaken(old: index) {
            guard let match = newIndexByID[node.id], !isTaken(new: match) else { continue }
            let candidate = new.nodes[match]
            guard Self.canPair(node, candidate),
                  !candidates.contradicts(old: index, new: match),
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
        func groups(_ graph: ControlFlowGraph, isTaken: (Int) -> Bool) -> [Key: [Int]] {
            var result: [Key: [Int]] = [:]
            for (index, node) in graph.nodes.enumerated() where !isTaken(index) && node.synthesis == nil {
                result[Key(kind: node.kind, label: node.label), default: []].append(index)
            }
            return result
        }
        let oldGroups = groups(old) { isTaken(old: $0) }
        let newGroups = groups(new) { isTaken(new: $0) }
        for (key, members) in oldGroups.sorted(by: { $0.value[0] < $1.value[0] }) {
            guard members.count == 1, let matches = newGroups[key], matches.count == 1 else { continue }
            install(old: members[0], new: matches[0], confidence: MatchConfidence(tier: .fuzzyTokens, score: 0.8))
        }
    }

    private func openMembers(old number: Int, _ projection: SyntaxProjection) -> [Int] {
        projection.old.members[number].filter { !isTaken(old: $0) }
    }

    private func openMembers(new number: Int, _ projection: SyntaxProjection) -> [Int] {
        projection.new.members[number].filter { !isTaken(new: $0) }
    }

    /// Whether both classes of a link still have an unpaired node.
    private func isOpen(_ link: SyntaxProjection.Link, projection: SyntaxProjection) -> Bool {
        projection.old.members[link.old].contains { !isTaken(old: $0) }
            && projection.new.members[link.new].contains { !isTaken(new: $0) }
    }

    /// Splits links into groups that compete for the same classes, in the order of each group's lowest old class.
    private static func groups(_ links: [SyntaxProjection.Link], oldClassCount: Int) -> [[SyntaxProjection.Link]] {
        // Old class i is element i and new class j is element oldClassCount + j of one union-find forest.
        var parent = Array(0 ... oldClassCount + (links.map(\.new).max() ?? 0))
        func root(_ element: Int) -> Int {
            var element = element
            while parent[element] != element {
                parent[element] = parent[parent[element]]
                element = parent[element]
            }
            return element
        }
        for link in links {
            let (oldRoot, newRoot) = (root(link.old), root(oldClassCount + link.new))
            parent[max(oldRoot, newRoot)] = min(oldRoot, newRoot)
        }
        return Dictionary(grouping: links) { root($0.old) }.sorted { $0.key < $1.key }.map(\.value)
    }

    /// The class pairs of one group of competing links with the most root links in total, then the most mapped
    /// syntax, then the most pairs of classes that share a node ID. Equal totals prefer pairs closer in source
    /// order; a tie left after that goes to the lower IDs. Each class stands in for its first unpaired node.
    private func heaviestPairs(
        _ links: [SyntaxProjection.Link],
        projection: SyntaxProjection
    ) -> [SyntaxProjection.Link] {
        guard links.count > 1 else { return links }
        var oldOpen: [Int: [Int]] = [:]
        var newOpen: [Int: [Int]] = [:]
        for link in links {
            oldOpen[link.old] = oldOpen[link.old] ?? openMembers(old: link.old, projection)
            newOpen[link.new] = newOpen[link.new] ?? openMembers(new: link.new, projection)
        }
        func first(old number: Int) -> FlowNode {
            old.nodes[oldOpen[number]?.first ?? projection.old.members[number][0]]
        }
        func first(new number: Int) -> FlowNode {
            new.nodes[newOpen[number]?.first ?? projection.new.members[number][0]]
        }
        func distance(_ link: SyntaxProjection.Link) -> Int {
            Self.distance(first(old: link.old).sourceOrder, first(new: link.new).sourceOrder)
        }
        func sharesID(_ link: SyntaxProjection.Link) -> Bool {
            let ids = Set((newOpen[link.new] ?? []).map { new.nodes[$0].id })
            return (oldOpen[link.old] ?? []).contains { ids.contains(old.nodes[$0].id) }
        }
        // Rows and columns in ID order, so that the assignment's own tie-break favors the lower IDs.
        let rows = oldOpen.keys.sorted { first(old: $0).id < first(old: $1).id }
        let columns = newOpen.keys.sorted { first(new: $0).id < first(new: $1).id }
        let allowed = Set(links)
        let farthest = links.map(distance).max() ?? 0
        // One root link outweighs all the syntax the group's links share.
        let scale = 1 + links.reduce(0) { $0 + (projection.weights[$1] ?? 0) }
        let matrix = rows.map { row in
            columns.map { column -> Int? in
                let link = SyntaxProjection.Link(old: row, new: column)
                guard allowed.contains(link), let weight = projection.weights[link] else { return nil }
                let syntax = (projection.rootLinks[link] ?? 0) * scale + weight
                return (syntax * 2 + (sharesID(link) ? 1 : 0)) * (farthest + 1) + farthest - distance(link)
            }
        }
        let solved = rows.count <= Self.assignmentLimit && columns.count <= Self.assignmentLimit
            ? OptimalAssignment.maximumWeightPairs(matrix)
            : Self.greedyPairs(matrix)
        return solved.map { SyntaxProjection.Link(old: rows[$0.row], new: columns[$0.column]) }
    }

    /// Pairs the unpaired nodes of two linked classes: nodes with equal IDs first, then nodes entered from nodes
    /// that paired with each other along edges of the same kind and label, then the rest in source order. The
    /// copies of a `defer` body follow the exits they were made for that way: two copies after one `try` statement,
    /// one for its throw and one for the normal end, differ only by their `.deferredFlow` edge's label.
    private mutating func pairMembers(old oldMembers: [Int], new newMembers: [Int], confidence: MatchConfidence) {
        let newByID = Dictionary(newMembers.map { (new.nodes[$0].id, $0) }) { first, _ in first }
        for oldIndex in oldMembers {
            if let match = newByID[old.nodes[oldIndex].id] {
                install(old: oldIndex, new: match, confidence: confidence)
            }
        }
        var membersByIncoming: [Incoming: [Int]] = [:]
        for newIndex in newMembers where !isTaken(new: newIndex) {
            for incoming in newIncoming[newIndex] {
                membersByIncoming[incoming, default: []].append(newIndex)
            }
        }
        var shared: [SyntaxProjection.Link: Int] = [:]
        for oldIndex in oldMembers where !isTaken(old: oldIndex) {
            for incoming in oldIncoming[oldIndex] {
                guard let partner = newByOld[incoming.source] else { continue }
                let counterpart = Incoming(source: partner, kind: incoming.kind, label: incoming.label)
                for newIndex in membersByIncoming[counterpart] ?? [] {
                    shared[SyntaxProjection.Link(old: oldIndex, new: newIndex), default: 0] += 1
                }
            }
        }
        for (link, _) in shared.sorted(by: { ($1.value, $0.key) < ($0.value, $1.key) }) {
            install(old: link.old, new: link.new, confidence: confidence)
        }
        let rest = zip(oldMembers.filter { !isTaken(old: $0) }, newMembers.filter { !isTaken(new: $0) })
        for (oldIndex, newIndex) in Array(rest) {
            install(old: oldIndex, new: newIndex, confidence: confidence)
        }
    }

    /// How far apart two source orders are, capped so that no graph can overflow the weights built from it.
    private static func distance(_ lhs: Int, _ rhs: Int) -> Int {
        let (difference, overflow) = lhs.subtractingReportingOverflow(rhs)
        return overflow ? distanceCap : Int(min(difference.magnitude, UInt(distanceCap)))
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
