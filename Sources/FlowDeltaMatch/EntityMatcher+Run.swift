import FlowDeltaCore

extension EntityMatcher {
    /// Old and new entities that share a tier's key, as indices into their sides, in side order.
    struct CandidateGroup {
        var old: [Int]
        var new: [Int]

        var isOneToOne: Bool {
            old.count == 1 && new.count == 1
        }

        /// How close two members sit in their own lists: 1 for the same rank, falling toward 0 as they drift apart.
        func rankSimilarity(row: Int, column: Int) -> Double {
            1 - Double(abs(row - column)) / Double(max(old.count, new.count))
        }
    }

    /// The state of one triage: both sides and the matches the tiers have made so far.
    final class Run {
        /// The largest side of a group that gets an optimal assignment; larger groups are paired greedily.
        static let assignmentLimit = 64

        let old: Side
        let new: Side
        let configuration: EntityMatcherConfiguration
        private(set) var matches: [EntityMatch] = []
        private var matchedIndices: [(old: Int, new: Int)] = []

        init(old: [SourceEntity], new: [SourceEntity], configuration: EntityMatcherConfiguration) {
            self.old = Side(old)
            self.new = Side(new)
            self.configuration = configuration
        }

        func record(old oldIndex: Int, new newIndex: Int, tier: MatchTier, score: Double) {
            old.markMatched(oldIndex)
            new.markMatched(newIndex)
            matchedIndices.append((oldIndex, newIndex))
            matches.append(EntityMatch(
                old: old.entities[oldIndex],
                new: new.entities[newIndex],
                confidence: MatchConfidence(tier: tier, score: min(max(score, 0), 1))
            ))
        }

        /// One change per match, in the order the matches were made.
        func changes() -> [EntityChange] {
            zip(matches, matchedIndices).map { match, indices in
                EntityChange(
                    kind: EntityMatcher.changeKind(
                        of: match,
                        bodiesDiffer: old.digest(indices.old) != new.digest(indices.new)
                    ),
                    old: match.old,
                    new: match.new,
                    confidence: match.confidence
                )
            }
        }

        /// Groups the unmatched entities of both sides by key, in the order the old side first shows each key.
        /// Keys that only one side has are dropped.
        func groups<Key: Hashable>(
            oldKey: (Int) -> Key?,
            newKey: (Int) -> Key?
        ) -> [CandidateGroup] {
            var slots: [Key: Int] = [:]
            var groups: [CandidateGroup] = []
            for index in old.unmatched {
                guard let key = oldKey(index) else { continue }
                if let slot = slots[key] {
                    groups[slot].old.append(index)
                } else {
                    slots[key] = groups.count
                    groups.append(CandidateGroup(old: [index], new: []))
                }
            }
            for index in new.unmatched {
                guard let key = newKey(index), let slot = slots[key] else { continue }
                groups[slot].new.append(index)
            }
            return groups.filter { !$0.new.isEmpty }
        }

        /// The pairs of a maximum-weight assignment over weights in 0…1, where nil forbids a pair. A group too large
        /// for an optimal assignment takes the heaviest pairs first.
        static func assign(_ weights: [[Double?]]) -> [(row: Int, column: Int)] {
            // Every allowed pair weighs at least 1, so even a zero weight beats leaving both unmatched.
            let scaled = weights.map { row in row.map { weight in weight.map { 1 + Int(($0 * 10000).rounded()) } } }
            let columns = scaled.first?.count ?? 0
            if scaled.count <= assignmentLimit, columns <= assignmentLimit {
                return OptimalAssignment.maximumWeightPairs(scaled)
            }
            return greedyPairs(scaled)
        }

        /// Heaviest first, then by row and column, skipping pairs whose row or column is taken.
        static func greedyPairs(_ weights: [[Int?]]) -> [(row: Int, column: Int)] {
            var cells: [(row: Int, column: Int, weight: Int)] = []
            for (row, values) in weights.enumerated() {
                for (column, weight) in values.enumerated() {
                    if let weight {
                        cells.append((row, column, weight))
                    }
                }
            }
            cells.sort { ($1.weight, $0.row, $0.column) < ($0.weight, $1.row, $1.column) }
            var usedRows = Set<Int>()
            var usedColumns = Set<Int>()
            var pairs: [(row: Int, column: Int)] = []
            for cell in cells where !usedRows.contains(cell.row) && !usedColumns.contains(cell.column) {
                usedRows.insert(cell.row)
                usedColumns.insert(cell.column)
                pairs.append((cell.row, cell.column))
            }
            return pairs.sorted { $0.row < $1.row }
        }
    }
}
