extension GumTreeMatching {
    /// Visits old nodes in post-order, so every container is scored after its children had their chance.
    ///
    /// An unmapped internal node considers the unmapped new nodes of its kind that contain the image of
    /// one of its mapped descendants, and takes the one with the highest Dice similarity at or above the
    /// threshold; ties go to the smaller post-order distance, then the smaller new ID. Each new pair, and
    /// finally the two roots, are recovered. Leaves are only paired by recovery, under mapped parents.
    mutating func matchBottomUp() {
        var visitedBy = Array(repeating: -1, count: new.count)
        for oldNode in old.postOrder {
            if oldNode == 0 {
                matchRoots()
            } else if !isMapped(old: oldNode), !old.isLeaf(oldNode) {
                let candidates = containerCandidates(for: oldNode, visitedBy: &visitedBy)
                if let best = bestContainer(for: oldNode, among: candidates) {
                    link(oldNode, best.node, score: best.dice)
                    recover(oldNode, best.node)
                }
            }
        }
    }

    private mutating func matchRoots() {
        guard !isMapped(old: 0), !isMapped(new: 0), old.kinds[0] == new.kinds[0] else { return }
        link(0, 0, score: dice(0, 0))
        recover(0, 0)
    }

    /// Unmapped, non-root new nodes of the old node's kind that are ancestors of its descendants' images,
    /// in the order the upward walks first reach them.
    private func containerCandidates(for oldNode: Int, visitedBy: inout [Int]) -> [Int] {
        var candidates: [Int] = []
        let kind = old.kinds[oldNode]
        for descendant in old.descendants(of: oldNode) {
            let image = oldToNew[descendant]
            guard image >= 0 else { continue }
            var ancestor = new.parents[image]
            while ancestor > 0, visitedBy[ancestor] != oldNode {
                visitedBy[ancestor] = oldNode
                if new.kinds[ancestor] == kind, !isMapped(new: ancestor) {
                    candidates.append(ancestor)
                }
                ancestor = new.parents[ancestor]
            }
        }
        return candidates
    }

    private func bestContainer(for oldNode: Int, among candidates: [Int]) -> (node: Int, dice: Double)? {
        var best: (node: Int, dice: Double, distance: Int)?
        for candidate in candidates {
            let similarity = dice(oldNode, candidate)
            guard similarity >= minimumDice else { continue }
            let distance = positionDistance(oldNode, candidate)
            if let current = best {
                if similarity < current.dice {
                    continue
                }
                if similarity == current.dice, distance > current.distance {
                    continue
                }
                if similarity == current.dice, distance == current.distance,
                   new.ids[candidate] >= new.ids[current.node]
                {
                    continue
                }
            }
            best = (candidate, similarity, distance)
        }
        return best.map { ($0.node, $0.dice) }
    }
}
