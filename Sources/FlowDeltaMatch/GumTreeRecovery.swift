extension GumTreeMatching {
    /// Sequence comparisons above this many cells keep only their common prefix and suffix.
    static let maximumSequenceCells = 1_000_000
    /// Token alignments above this many sibling pairs are skipped.
    static let maximumAlignmentCells = 10000

    /// Pairs the unmapped children of a newly mapped pair, then the children of the pairs that creates.
    ///
    /// The steps run in order on the children still unmapped after the previous step:
    /// 1. the longest common subsequence of isomorphism classes, mapping whole subtrees;
    /// 2. the longest common subsequence of shapes, mapping whole subtrees that differ only in leaf text;
    /// 3. kinds with exactly one unmapped child on each side;
    /// 4. an order-preserving alignment that maximizes the summed token Dice of same-kind pairs at or
    ///    above the threshold, which tolerates unequal sibling counts.
    ///
    /// Pairs from steps 3 and 4 are recovered in turn. Their subtrees are disjoint, so the order of that
    /// work does not change the result.
    mutating func recover(_ oldNode: Int, _ newNode: Int) {
        var pending = [(old: oldNode, new: newNode)]
        while let next = pending.popLast() {
            pending += recoverChildren(next.old, next.new)
        }
    }

    private mutating func recoverChildren(_ oldNode: Int, _ newNode: Int) -> [(old: Int, new: Int)] {
        var oldChildren = old.children[oldNode].filter { !isMapped(old: $0) }
        var newChildren = new.children[newNode].filter { !isMapped(new: $0) }
        guard !oldChildren.isEmpty, !newChildren.isEmpty else { return [] }

        for keys in [(old.isomorphism, new.isomorphism), (old.shapes, new.shapes)] {
            let pairs = Self.longestCommonSubsequence(oldChildren.map { keys.0[$0] }, newChildren.map { keys.1[$0] })
            for (oldIndex, newIndex) in pairs {
                linkSubtrees(oldChildren[oldIndex], newChildren[newIndex])
            }
            oldChildren.removeAll { isMapped(old: $0) }
            newChildren.removeAll { isMapped(new: $0) }
            guard !oldChildren.isEmpty, !newChildren.isEmpty else { return [] }
        }

        var recovered = matchUniqueKinds(oldChildren, newChildren)
        oldChildren.removeAll { isMapped(old: $0) }
        newChildren.removeAll { isMapped(new: $0) }
        recovered += alignByTokens(oldChildren, newChildren)
        return recovered
    }

    /// Maps the children whose kind occurs exactly once among the unmapped children on each side.
    private mutating func matchUniqueKinds(_ oldChildren: [Int], _ newChildren: [Int]) -> [(old: Int, new: Int)] {
        var oldCounts: [Int: Int] = [:]
        var newByKind: [Int: [Int]] = [:]
        for child in oldChildren {
            oldCounts[old.kinds[child], default: 0] += 1
        }
        for child in newChildren {
            newByKind[new.kinds[child], default: []].append(child)
        }
        var pairs: [(old: Int, new: Int)] = []
        for oldChild in oldChildren where oldCounts[old.kinds[oldChild]] == 1 {
            guard let peers = newByKind[old.kinds[oldChild]], peers.count == 1 else { continue }
            let score = gumTreeTokenDice(old.tokenBag(of: oldChild), new.tokenBag(of: peers[0]))
            if link(oldChild, peers[0], score: score) {
                pairs.append((oldChild, peers[0]))
            }
        }
        return pairs
    }

    /// Maps same-kind siblings in order so their summed token Dice is as large as possible, counting only
    /// pairs at or above the threshold. Ties prefer pairing earlier siblings.
    private mutating func alignByTokens(_ oldChildren: [Int], _ newChildren: [Int]) -> [(old: Int, new: Int)] {
        let rows = oldChildren.count
        let columns = newChildren.count
        guard rows > 0, columns > 0, rows * columns <= Self.maximumAlignmentCells else { return [] }
        let newKinds = Set(newChildren.map { new.kinds[$0] })
        let oldKinds = Set(oldChildren.map { old.kinds[$0] })
        let oldBags = oldChildren.map { newKinds.contains(old.kinds[$0]) ? old.tokenBag(of: $0) : [] }
        let newBags = newChildren.map { oldKinds.contains(new.kinds[$0]) ? new.tokenBag(of: $0) : [] }
        var weights = Array(repeating: -1.0, count: rows * columns)
        for row in 0 ..< rows {
            for column in 0 ..< columns where old.kinds[oldChildren[row]] == new.kinds[newChildren[column]] {
                let similarity = gumTreeTokenDice(oldBags[row], newBags[column])
                if similarity >= minimumDice {
                    weights[row * columns + column] = similarity
                }
            }
        }
        let pairs = Self.maximumWeightAlignment(rows: rows, columns: columns, weights: weights)
        var linked: [(old: Int, new: Int)] = []
        for (row, column) in pairs {
            let oldChild = oldChildren[row]
            let newChild = newChildren[column]
            if link(oldChild, newChild, score: weights[row * columns + column]) {
                linked.append((oldChild, newChild))
            }
        }
        return linked
    }

    /// Index pairs of a longest common subsequence. The common prefix and suffix are always kept;
    /// between them, ties prefer earlier pairs, and an oversized middle is left unpaired.
    static func longestCommonSubsequence(_ lhs: [Int], _ rhs: [Int]) -> [(Int, Int)] {
        var prefix = 0
        while prefix < lhs.count, prefix < rhs.count, lhs[prefix] == rhs[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < lhs.count - prefix, suffix < rhs.count - prefix,
              lhs[lhs.count - 1 - suffix] == rhs[rhs.count - 1 - suffix]
        {
            suffix += 1
        }
        var pairs = (0 ..< prefix).map { ($0, $0) }
        let rows = lhs.count - prefix - suffix
        let columns = rhs.count - prefix - suffix
        if rows > 0, columns > 0, rows * columns <= maximumSequenceCells {
            // lengths[row][column] is the LCS length of the suffixes starting there.
            let width = columns + 1
            var lengths = Array(repeating: 0, count: (rows + 1) * width)
            for row in (0 ..< rows).reversed() {
                for column in (0 ..< columns).reversed() {
                    lengths[row * width + column] = if lhs[prefix + row] == rhs[prefix + column] {
                        lengths[(row + 1) * width + column + 1] + 1
                    } else {
                        max(lengths[(row + 1) * width + column], lengths[row * width + column + 1])
                    }
                }
            }
            var row = 0
            var column = 0
            while row < rows, column < columns {
                if lhs[prefix + row] == rhs[prefix + column] {
                    pairs.append((prefix + row, prefix + column))
                    row += 1
                    column += 1
                } else if lengths[(row + 1) * width + column] >= lengths[row * width + column + 1] {
                    row += 1
                } else {
                    column += 1
                }
            }
        }
        pairs += (0 ..< suffix).reversed().map { (lhs.count - 1 - $0, rhs.count - 1 - $0) }
        return pairs
    }

    /// Index pairs of an order-preserving matching that maximizes the summed weight, where negative
    /// weights forbid a pair. Ties prefer pairing earlier rows, then skipping a row over a column.
    static func maximumWeightAlignment(rows: Int, columns: Int, weights: [Double]) -> [(Int, Int)] {
        enum Step: UInt8 {
            case pair
            case skipRow
            case skipColumn
        }
        let width = columns + 1
        var best = Array(repeating: 0.0, count: (rows + 1) * width)
        var steps = Array(repeating: Step.skipRow, count: (rows + 1) * width)
        for row in (0 ..< rows).reversed() {
            for column in (0 ..< columns).reversed() {
                let cell = row * width + column
                var value = best[cell + width]
                var step = Step.skipRow
                if best[cell + 1] > value {
                    value = best[cell + 1]
                    step = .skipColumn
                }
                let weight = weights[row * columns + column]
                if weight >= 0, weight + best[cell + width + 1] >= value {
                    value = weight + best[cell + width + 1]
                    step = .pair
                }
                best[cell] = value
                steps[cell] = step
            }
        }
        var pairs: [(Int, Int)] = []
        var row = 0
        var column = 0
        while row < rows, column < columns {
            switch steps[row * width + column] {
            case .pair:
                pairs.append((row, column))
                row += 1
                column += 1
            case .skipRow:
                row += 1
            case .skipColumn:
                column += 1
            }
        }
        return pairs
    }
}
