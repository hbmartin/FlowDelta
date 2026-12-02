import FlowDeltaCore

/// The mutable state of one GumTree match: two indexed trees and the mappings found so far.
///
/// The phases run in order: `matchTopDown()` anchors isomorphic subtrees, `matchBottomUp()` maps
/// containers whose descendants already correspond and recovers their children, and `editScript()`
/// reports the result. Scores follow one rule throughout: 1 for an identical anchor, the Dice
/// similarity of mapped descendants for a bottom-up container, and the token similarity of the pair for
/// a recovered one.
struct GumTreeMatching {
    /// Ambiguous top-down groups with more pairings than this are left to recovery, which aligns them
    /// in order under their mapped parents instead.
    static let maximumAmbiguousPairs = 4096

    let old: GumTreeTreeIndex
    let new: GumTreeTreeIndex
    let minimumHeight: Int
    let minimumDice: Double
    /// The new node mapped to each old node, or -1.
    private(set) var oldToNew: [Int]
    /// The old node mapped to each new node, or -1.
    private(set) var newToOld: [Int]
    /// The score of each old node's mapping.
    private(set) var scores: [Double]

    init(old: GumTreeTreeIndex, new: GumTreeTreeIndex, configuration: GumTreeConfiguration) {
        self.old = old
        self.new = new
        minimumHeight = max(1, configuration.minimumAnchorHeight)
        minimumDice = configuration.minimumDiceSimilarity
        oldToNew = Array(repeating: -1, count: old.count)
        newToOld = Array(repeating: -1, count: new.count)
        scores = Array(repeating: 0, count: old.count)
    }

    func isMapped(old node: Int) -> Bool {
        oldToNew[node] >= 0
    }

    func isMapped(new node: Int) -> Bool {
        newToOld[node] >= 0
    }

    /// Maps two unmapped nodes of the same kind; returns whether it did.
    @discardableResult
    mutating func link(_ oldNode: Int, _ newNode: Int, score: Double) -> Bool {
        guard oldToNew[oldNode] < 0, newToOld[newNode] < 0, old.kinds[oldNode] == new.kinds[newNode] else {
            return false
        }
        oldToNew[oldNode] = newNode
        newToOld[newNode] = oldNode
        scores[oldNode] = min(1, max(0, score))
        return true
    }

    /// Maps two subtrees of the same shape node by node. Each pair scores the share of its aligned leaves
    /// whose labels agree, so every pair of an isomorphic subtree scores 1. Already mapped nodes keep
    /// their mapping.
    mutating func linkSubtrees(_ oldNode: Int, _ newNode: Int) {
        let size = old.sizes[oldNode]
        guard size == new.sizes[newNode] else { return }
        var leaves = Array(repeating: 0, count: size + 1)
        var agreeing = Array(repeating: 0, count: size + 1)
        for offset in 0 ..< size {
            let isLeaf = old.isLeaf(oldNode + offset)
            let agrees = isLeaf && old.isomorphism[oldNode + offset] == new.isomorphism[newNode + offset]
            leaves[offset + 1] = leaves[offset] + (isLeaf ? 1 : 0)
            agreeing[offset + 1] = agreeing[offset] + (agrees ? 1 : 0)
        }
        for offset in 0 ..< size {
            let end = offset + old.sizes[oldNode + offset]
            let leafCount = leaves[end] - leaves[offset]
            let agreeCount = agreeing[end] - agreeing[offset]
            let score = leafCount == 0 ? 1 : Double(agreeCount) / Double(leafCount)
            link(oldNode + offset, newNode + offset, score: score)
        }
    }

    /// Dice similarity of two containers: twice the old descendants mapped into the new node's
    /// descendants, over both descendant counts. Two leaves compare their tokens instead.
    func dice(_ oldNode: Int, _ newNode: Int) -> Double {
        let oldDescendants = old.sizes[oldNode] - 1
        let newDescendants = new.sizes[newNode] - 1
        guard oldDescendants + newDescendants > 0 else {
            return gumTreeTokenDice(old.tokenBag(of: oldNode), new.tokenBag(of: newNode))
        }
        var shared = 0
        for descendant in old.descendants(of: oldNode) {
            let image = oldToNew[descendant]
            if image >= 0, new.isDescendant(image, of: newNode) {
                shared += 1
            }
        }
        return 2 * Double(shared) / Double(oldDescendants + newDescendants)
    }

    /// How far apart two nodes sit in their trees' post-order walks.
    func positionDistance(_ oldNode: Int, _ newNode: Int) -> Int {
        abs(old.postRanks[oldNode] - new.postRanks[newNode])
    }
}

// MARK: - Top-down

extension GumTreeMatching {
    private struct Candidate {
        let old: Int
        let new: Int
        let parentDice: Double
        let distance: Int
    }

    /// Maps isomorphic subtrees from the tallest down. A class with one subtree in each tree maps
    /// directly; ambiguous classes become candidates, resolved once every height is done by the Dice
    /// similarity of their parents, then post-order distance, then IDs.
    mutating func matchTopDown() {
        var oldBuckets = Array(repeating: [Int](), count: old.heights[0] + 1)
        var newBuckets = Array(repeating: [Int](), count: new.heights[0] + 1)
        oldBuckets[old.heights[0]].append(0)
        newBuckets[new.heights[0]].append(0)
        var ambiguous: [(old: Int, new: Int)] = []
        var height = max(old.heights[0], new.heights[0])
        while height >= minimumHeight {
            let oldNodes = height < oldBuckets.count ? oldBuckets[height].sorted() : []
            let newNodes = height < newBuckets.count ? newBuckets[height].sorted() : []
            let opened = matchIsomorphic(oldNodes, newNodes, ambiguous: &ambiguous)
            for node in opened.old {
                for child in old.children[node] {
                    oldBuckets[old.heights[child]].append(child)
                }
            }
            for node in opened.new {
                for child in new.children[node] {
                    newBuckets[new.heights[child]].append(child)
                }
            }
            height -= 1
        }
        resolve(ambiguous)
    }

    /// Maps unique isomorphic pairs among same-height nodes, collects ambiguous ones, and returns the
    /// nodes without an isomorphic partner so their children are examined next.
    private mutating func matchIsomorphic(
        _ oldNodes: [Int],
        _ newNodes: [Int],
        ambiguous: inout [(old: Int, new: Int)]
    ) -> (old: [Int], new: [Int]) {
        var oldByClass: [Int: [Int]] = [:]
        var newByClass: [Int: [Int]] = [:]
        for node in oldNodes {
            oldByClass[old.isomorphism[node], default: []].append(node)
        }
        for node in newNodes {
            newByClass[new.isomorphism[node], default: []].append(node)
        }
        var openedOld: [Int] = []
        var handled = Set<Int>()
        for node in oldNodes {
            let isoClass = old.isomorphism[node]
            guard let newGroup = newByClass[isoClass] else {
                openedOld.append(node)
                continue
            }
            guard handled.insert(isoClass).inserted, let oldGroup = oldByClass[isoClass] else { continue }
            let isUnique = old.isomorphismCounts[isoClass] == 1 && new.isomorphismCounts[isoClass] == 1
            if isUnique, oldGroup.count == 1, newGroup.count == 1 {
                linkSubtrees(oldGroup[0], newGroup[0])
            } else if oldGroup.count * newGroup.count <= Self.maximumAmbiguousPairs {
                for oldNode in oldGroup {
                    for newNode in newGroup {
                        ambiguous.append((oldNode, newNode))
                    }
                }
            }
        }
        let openedNew = newNodes.filter { oldByClass[new.isomorphism[$0]] == nil }
        return (openedOld, openedNew)
    }

    private mutating func resolve(_ ambiguous: [(old: Int, new: Int)]) {
        guard !ambiguous.isEmpty else { return }
        var parentDice: [Int: Double] = [:]
        let candidates = ambiguous.map { pair -> Candidate in
            let oldParent = old.parents[pair.old]
            let newParent = new.parents[pair.new]
            var similarity = 0.0
            if oldParent >= 0, newParent >= 0 {
                let key = oldParent * new.count + newParent
                if let known = parentDice[key] {
                    similarity = known
                } else {
                    similarity = dice(oldParent, newParent)
                    parentDice[key] = similarity
                }
            }
            return Candidate(
                old: pair.old,
                new: pair.new,
                parentDice: similarity,
                distance: positionDistance(pair.old, pair.new)
            )
        }
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.parentDice != rhs.parentDice {
                return lhs.parentDice > rhs.parentDice
            }
            if lhs.distance != rhs.distance {
                return lhs.distance < rhs.distance
            }
            return (old.ids[lhs.old], new.ids[lhs.new]) < (old.ids[rhs.old], new.ids[rhs.new])
        }
        for candidate in ordered where !isMapped(old: candidate.old) && !isMapped(new: candidate.new) {
            linkSubtrees(candidate.old, candidate.new)
        }
    }
}
