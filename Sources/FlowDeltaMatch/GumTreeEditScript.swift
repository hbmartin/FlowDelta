import FlowDeltaCore
import Foundation

extension GumTreeMatching {
    /// The mappings and the edit operations they imply.
    ///
    /// - `delete`: an unmapped old node; `insert`: an unmapped new node.
    /// - `update`: two mapped leaves whose trimmed text differs, or two mapped inner nodes whose uncovered text
    ///   (`SyntaxNode.uncoveredTextLabel`) differs.
    /// - `move`: a mapped node whose parent maps elsewhere, or whose parent maps to its new parent but
    ///   which falls outside the longest run of siblings that kept their relative order.
    ///
    /// A node ID that occurs twice in one tree is mapped once; later duplicates are returned so the
    /// caller can report them.
    func editScript() -> (script: EditScript, duplicateIDs: [StableID]) {
        var mappings: [SyntaxMapping] = []
        var duplicateIDs: [StableID] = []
        var mappedOldIDs = Set<StableID>(minimumCapacity: old.count)
        var mappedNewIDs = Set<StableID>(minimumCapacity: new.count)
        var operations: [EditOperation] = []
        for oldNode in 0 ..< old.count {
            let newNode = oldToNew[oldNode]
            guard newNode >= 0 else {
                operations.append(EditOperation(kind: .delete, oldID: old.ids[oldNode], newID: nil))
                continue
            }
            let oldID = old.ids[oldNode]
            let newID = new.ids[newNode]
            guard !mappedOldIDs.contains(oldID), !mappedNewIDs.contains(newID) else {
                duplicateIDs.append(mappedOldIDs.contains(oldID) ? oldID : newID)
                continue
            }
            mappedOldIDs.insert(oldID)
            mappedNewIDs.insert(newID)
            mappings.append(SyntaxMapping(
                oldID: oldID,
                newID: newID,
                confidence: MatchConfidence(tier: .gumTree, score: scores[oldNode])
            ))
            if isUpdated(old: oldNode, new: newNode) {
                operations.append(EditOperation(kind: .update, oldID: oldID, newID: newID))
            }
        }
        for newNode in 0 ..< new.count where !isMapped(new: newNode) {
            operations.append(EditOperation(kind: .insert, oldID: nil, newID: new.ids[newNode]))
        }
        for oldNode in movedNodes() {
            operations.append(EditOperation(kind: .move, oldID: old.ids[oldNode], newID: new.ids[oldToNew[oldNode]]))
        }
        operations.sort(by: Self.operationOrder)
        return (EditScript(mappings: mappings, operations: operations), duplicateIDs)
    }

    /// Mapped non-root nodes that changed parent or left the longest in-order run among their siblings.
    private func movedNodes() -> [Int] {
        var moved: [Int] = []
        var kept: [Int] = []
        var positions: [Int] = []
        for parent in 0 ..< old.count where !old.isLeaf(parent) {
            let parentImage = oldToNew[parent]
            var isOrdered = true
            kept.removeAll(keepingCapacity: true)
            positions.removeAll(keepingCapacity: true)
            for child in old.children[parent] {
                let image = oldToNew[child]
                guard image >= 0, new.parents[image] >= 0 else { continue }
                guard parentImage >= 0, new.parents[image] == parentImage else {
                    moved.append(child)
                    continue
                }
                let position = new.siblingIndices[image]
                if let previous = positions.last, previous > position {
                    isOrdered = false
                }
                kept.append(child)
                positions.append(position)
            }
            guard !isOrdered else { continue }
            let inRun = Self.longestIncreasingRun(positions)
            for (index, child) in kept.enumerated() where !inRun[index] {
                moved.append(child)
            }
        }
        return moved
    }

    /// Marks the members of a longest strictly increasing subsequence of distinct values. Among equally
    /// long runs, the one ending with the latest smallest tails is kept.
    static func longestIncreasingRun(_ values: [Int]) -> [Bool] {
        var tails: [Int] = []
        var predecessors = Array(repeating: -1, count: values.count)
        for (index, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if values[tails[middle]] < value {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            predecessors[index] = low > 0 ? tails[low - 1] : -1
            if low == tails.count {
                tails.append(index)
            } else {
                tails[low] = index
            }
        }
        var inRun = Array(repeating: false, count: values.count)
        var cursor = tails.last ?? -1
        while cursor >= 0 {
            inRun[cursor] = true
            cursor = predecessors[cursor]
        }
        return inRun
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether two mapped nodes changed their own text: two leaves their trimmed text, two inner nodes the text
    /// none of their children covers.
    private func isUpdated(old oldNode: Int, new newNode: Int) -> Bool {
        switch (old.isLeaf(oldNode), new.isLeaf(newNode)) {
        case (true, true):
            Self.trimmed(old.texts[oldNode]) != Self.trimmed(new.texts[newNode])
        case (false, false):
            old.uncoveredTexts[oldNode] != new.uncoveredTexts[newNode]
        default:
            false
        }
    }

    private static func operationOrder(_ lhs: EditOperation, _ rhs: EditOperation) -> Bool {
        let leftRank = rank(lhs.kind)
        let rightRank = rank(rhs.kind)
        if leftRank != rightRank {
            return leftRank < rightRank
        }
        let leftKey = lhs.oldID?.rawValue ?? lhs.newID?.rawValue ?? ""
        let rightKey = rhs.oldID?.rawValue ?? rhs.newID?.rawValue ?? ""
        return (leftKey, lhs.newID?.rawValue ?? "") < (rightKey, rhs.newID?.rawValue ?? "")
    }

    private static func rank(_ kind: EditOperationKind) -> Int {
        switch kind {
        case .delete: 0
        case .move: 1
        case .update: 2
        case .insert: 3
        }
    }
}
