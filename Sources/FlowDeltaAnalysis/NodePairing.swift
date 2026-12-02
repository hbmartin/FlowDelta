import FlowDeltaCore
import Foundation

/// The one-to-one node pairs the pairing ladder in `MatchedFlowDeltaBuilder.nodePairs` has made so far, and how
/// confident each is. Nodes are addressed by their index in their graph's `nodes`, which the graph sorts by source
/// order and then ID, so index order is a total order that no hashing affects.
///
/// A node that repeats an earlier node's ID, which only a malformed or hand-edited report can hold, is taken from
/// the start and never pairs, so the pairs stay one-to-one by ID as well as by node.
struct NodePairing {
    let old: ControlFlowGraph
    let new: ControlFlowGraph
    let oldIndexByID: [StableID: Int]
    let newIndexByID: [StableID: Int]
    /// The nodes each node's incoming edges come from, by node index.
    let oldPredecessors: [[Int]]
    let newPredecessors: [[Int]]
    private let oldRepeats: Set<Int>
    private let newRepeats: Set<Int>
    private(set) var newByOld: [Int: Int] = [:]
    private(set) var oldByNew: [Int: Int] = [:]
    private var confidenceByOld: [Int: MatchConfidence] = [:]

    init(old: ControlFlowGraph, new: ControlFlowGraph) {
        self.old = old
        self.new = new
        (oldIndexByID, oldRepeats) = Self.index(old)
        (newIndexByID, newRepeats) = Self.index(new)
        oldPredecessors = Self.predecessors(in: old, indexByID: oldIndexByID)
        newPredecessors = Self.predecessors(in: new, indexByID: newIndexByID)
    }

    /// Whether a builder could have made the two nodes from the same statement: they are of the same kind, and
    /// either neither is synthesized or both were synthesized for the same role.
    static func canPair(_ old: FlowNode, _ new: FlowNode) -> Bool {
        old.kind == new.kind && old.synthesis?.role == new.synthesis?.role
    }

    /// Whether the old node is paired or repeats an earlier ID, so that no step may pair it.
    func isTaken(old index: Int) -> Bool {
        newByOld[index] != nil || oldRepeats.contains(index)
    }

    /// Whether the new node is paired or repeats an earlier ID, so that no step may pair it.
    func isTaken(new index: Int) -> Bool {
        oldByNew[index] != nil || newRepeats.contains(index)
    }

    func confidence(ofOld index: Int) -> MatchConfidence? {
        confidenceByOld[index]
    }

    /// Pairs two nodes by index unless either is taken.
    mutating func install(old oldIndex: Int, new newIndex: Int, confidence: MatchConfidence) {
        guard !isTaken(old: oldIndex), !isTaken(new: newIndex) else { return }
        newByOld[oldIndex] = newIndex
        oldByNew[newIndex] = oldIndex
        confidenceByOld[oldIndex] = confidence
    }

    /// Pairs the first nodes with the two IDs unless either is missing or taken.
    mutating func install(old oldID: StableID, new newID: StableID, confidence: MatchConfidence) {
        guard let oldIndex = oldIndexByID[oldID], let newIndex = newIndexByID[newID] else { return }
        install(old: oldIndex, new: newIndex, confidence: confidence)
    }

    /// Every pair, in source order.
    var pairs: [NodePair] {
        old.nodes.indices.compactMap { oldIndex in
            guard let newIndex = newByOld[oldIndex], let confidence = confidenceByOld[oldIndex] else { return nil }
            return NodePair(old: old.nodes[oldIndex], new: new.nodes[newIndex], confidence: confidence)
        }
    }

    /// The first index of each ID, and the indices of nodes that repeat an earlier ID.
    private static func index(_ graph: ControlFlowGraph) -> (byID: [StableID: Int], repeats: Set<Int>) {
        var byID: [StableID: Int] = [:]
        var repeats: Set<Int> = []
        for (index, node) in graph.nodes.enumerated() {
            if byID[node.id] == nil {
                byID[node.id] = index
            } else {
                repeats.insert(index)
            }
        }
        return (byID, repeats)
    }

    private static func predecessors(in graph: ControlFlowGraph, indexByID: [StableID: Int]) -> [[Int]] {
        var result = Array(repeating: Set<Int>(), count: graph.nodes.count)
        for edge in graph.edges {
            guard let source = indexByID[edge.source], let target = indexByID[edge.target] else { continue }
            result[target].insert(source)
        }
        return result.map { $0.sorted() }
    }
}

/// The nodes of one graph grouped by their syntax roots, kind and synthesized role.
///
/// A builder gives every copy of a `defer` or `finally` body, one per exit, the same roots. Projection links such a
/// class once instead of linking every pair of copies, and pairs the copies of two linked classes among themselves.
struct RootClasses {
    private struct Key: Hashable {
        let roots: [StableID]
        let kind: FlowNodeKind
        let role: String?
    }

    /// The members of each class by node index, ascending; classes are numbered by their first member.
    let members: [[Int]]
    /// The class of each node index, or nil for a node without syntax roots or one that repeats an earlier ID.
    let classOf: [Int?]

    init(graph: ControlFlowGraph) {
        var numbers: [Key: Int] = [:]
        var members: [[Int]] = []
        var classOf: [Int?] = Array(repeating: nil, count: graph.nodes.count)
        var seen: Set<StableID> = []
        for (index, node) in graph.nodes.enumerated() where seen.insert(node.id).inserted && !node.syntaxIDs.isEmpty {
            let key = Key(roots: Set(node.syntaxIDs).sorted(), kind: node.kind, role: node.synthesis?.role)
            let number: Int
            if let existing = numbers[key] {
                number = existing
            } else {
                number = members.count
                numbers[key] = number
                members.append([])
            }
            members[number].append(index)
            classOf[index] = number
        }
        self.members = members
        self.classOf = classOf
    }
}
