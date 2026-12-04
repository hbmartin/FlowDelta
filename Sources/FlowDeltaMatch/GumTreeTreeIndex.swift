import FlowDeltaCore
import Foundation

/// Dense integer identities for the strings and subtree classes of one match.
///
/// Both trees of a match share one interner, so equal integers mean equal values across the trees.
/// The dictionaries are only ever looked up, never iterated, so no result depends on their order.
struct GumTreeInterner {
    /// Source text can differ even when Swift's String comparison considers it canonically equivalent.
    private struct ExactString: Hashable {
        let value: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.value.utf8.elementsEqual(rhs.value.utf8)
        }

        func hash(into hasher: inout Hasher) {
            var text = value
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private struct ClassKey: Hashable {
        let kind: Int
        let label: Int
        let children: [Int]
    }

    private var strings: [ExactString: Int] = [:]
    private var isomorphismClasses: [ClassKey: Int] = [:]
    private var shapeClasses: [ClassKey: Int] = [:]

    mutating func string(_ value: String) -> Int {
        let key = ExactString(value: value)
        if let existing = strings[key] {
            return existing
        }
        let id = strings.count
        strings[key] = id
        return id
    }

    /// The class of subtrees with this kind, label and child classes: equal classes are isomorphic. A leaf's label is
    /// its text and an inner node's its uncovered text, or -1 when it has none.
    mutating func isomorphismClass(kind: Int, label: Int, children: [Int]) -> Int {
        Self.intern(ClassKey(kind: kind, label: label, children: children), in: &isomorphismClasses)
    }

    /// The class of subtrees with this kind and child shapes, ignoring every label.
    mutating func shapeClass(kind: Int, children: [Int]) -> Int {
        Self.intern(ClassKey(kind: kind, label: -1, children: children), in: &shapeClasses)
    }

    private static func intern(_ key: ClassKey, in table: inout [ClassKey: Int]) -> Int {
        if let existing = table[key] {
            return existing
        }
        let id = table.count
        table[key] = id
        return id
    }
}

/// Facts about one syntax tree that GumTree reads many times, computed once in O(n).
///
/// Nodes are numbered in preorder, so a node's descendants are the contiguous range after it and
/// `parents`, `sizes` and every per-node array are indexed by that number. The root is node 0.
struct GumTreeTreeIndex {
    let ids: [StableID]
    /// What an update compares: a leaf's trimmed text, or the trimmed text no child of an inner node covers.
    let ownTexts: [String]
    /// An inner node's interned `SyntaxNode.uncoveredTextLabel`; -1 for a leaf or an inner node without one.
    let uncoveredTexts: [Int]
    let parents: [Int]
    let children: [[Int]]
    /// The node's index among its parent's children; 0 for the root.
    let siblingIndices: [Int]
    /// The number of nodes in the subtree, including the node itself.
    let sizes: [Int]
    /// 1 for a leaf, otherwise one more than the tallest child.
    let heights: [Int]
    /// The node's rank in a post-order walk, where every child precedes its parent.
    let postRanks: [Int]
    /// Node numbers in post-order.
    let postOrder: [Int]
    let kinds: [Int]
    /// Kind, leaf label or uncovered text, and children: equal values mean isomorphic subtrees.
    let isomorphism: [Int]
    /// Kind and child shapes without labels: equal values mean the subtrees differ at most in leaf text.
    let shapes: [Int]
    /// A leaf's normalized token, or -1 for an internal node, a comment or blank text.
    let tokens: [Int]
    /// How many subtrees of each isomorphism class the tree holds.
    let isomorphismCounts: [Int: Int]

    var count: Int {
        ids.count
    }

    init(root: SyntaxNode, interner: inout GumTreeInterner) {
        var nodes: [SyntaxNode] = []
        var parents: [Int] = []
        var depths: [Int] = []
        var pending: [(node: SyntaxNode, parent: Int, depth: Int)] = [(root, -1, 0)]
        while let next = pending.popLast() {
            let number = nodes.count
            nodes.append(next.node)
            parents.append(next.parent)
            depths.append(next.depth)
            for child in next.node.children.reversed() {
                pending.append((child, number, next.depth + 1))
            }
        }

        let count = nodes.count
        var children = Array(repeating: [Int](), count: count)
        var siblingIndices = Array(repeating: 0, count: count)
        for node in 1 ..< count {
            siblingIndices[node] = children[parents[node]].count
            children[parents[node]].append(node)
        }

        var sizes = Array(repeating: 1, count: count)
        var heights = Array(repeating: 1, count: count)
        var kinds = Array(repeating: 0, count: count)
        var isomorphism = Array(repeating: 0, count: count)
        var shapes = Array(repeating: 0, count: count)
        var tokens = Array(repeating: -1, count: count)
        var uncoveredTexts = Array(repeating: -1, count: count)
        var ownTexts = Array(repeating: "", count: count)
        var isomorphismCounts: [Int: Int] = [:]
        for node in (0 ..< count).reversed() {
            let syntax = nodes[node]
            let kind = interner.string(syntax.kind)
            let childNodes = children[node]
            kinds[node] = kind
            if childNodes.isEmpty {
                let label = interner.string(syntax.structuralLeafText)
                isomorphism[node] = interner.isomorphismClass(kind: kind, label: label, children: [])
                shapes[node] = interner.shapeClass(kind: kind, children: [])
                ownTexts[node] = syntax.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let token = Self.token(of: syntax) {
                    tokens[node] = interner.string(token)
                }
            } else {
                for child in childNodes {
                    sizes[node] += sizes[child]
                    heights[node] = max(heights[node], heights[child] + 1)
                }
                if let uncovered = syntax.uncoveredTextLabel {
                    uncoveredTexts[node] = interner.string(uncovered)
                    ownTexts[node] = syntax.uncoveredText.map(\.text).joined()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                isomorphism[node] = interner.isomorphismClass(
                    kind: kind,
                    label: uncoveredTexts[node],
                    children: childNodes.map { isomorphism[$0] }
                )
                shapes[node] = interner.shapeClass(kind: kind, children: childNodes.map { shapes[$0] })
            }
            isomorphismCounts[isomorphism[node], default: 0] += 1
        }

        // In preorder numbering, a node's post-order rank is its last descendant minus its depth.
        var postRanks = Array(repeating: 0, count: count)
        var postOrder = Array(repeating: 0, count: count)
        for node in 0 ..< count {
            let rank = node + sizes[node] - 1 - depths[node]
            postRanks[node] = rank
            postOrder[rank] = node
        }

        ids = nodes.map(\.id)
        self.ownTexts = ownTexts
        self.uncoveredTexts = uncoveredTexts
        self.parents = parents
        self.children = children
        self.siblingIndices = siblingIndices
        self.sizes = sizes
        self.heights = heights
        self.postRanks = postRanks
        self.postOrder = postOrder
        self.kinds = kinds
        self.isomorphism = isomorphism
        self.shapes = shapes
        self.tokens = tokens
        self.isomorphismCounts = isomorphismCounts
    }

    func isLeaf(_ node: Int) -> Bool {
        sizes[node] == 1
    }

    func descendants(of node: Int) -> Range<Int> {
        node + 1 ..< node + sizes[node]
    }

    func isDescendant(_ node: Int, of ancestor: Int) -> Bool {
        node > ancestor && node < ancestor + sizes[ancestor]
    }

    /// The subtree's leaf tokens, sorted so two bags compare by merging.
    func tokenBag(of node: Int) -> [Int] {
        tokens[node ..< node + sizes[node]].filter { $0 >= 0 }.sorted()
    }

    /// The token that similarity compares, matching `SyntaxNode.normalizedTokens`.
    private static func token(of leaf: SyntaxNode) -> String? {
        let token = leaf.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty || leaf.kind == "comment" ? nil : token
    }
}

/// Dice similarity of two sorted token bags: twice the shared tokens over the total, 1 when both are empty.
func gumTreeTokenDice(_ lhs: [Int], _ rhs: [Int]) -> Double {
    guard !lhs.isEmpty || !rhs.isEmpty else { return 1 }
    var left = 0
    var right = 0
    var shared = 0
    while left < lhs.count, right < rhs.count {
        if lhs[left] == rhs[right] {
            shared += 1
            left += 1
            right += 1
        } else if lhs[left] < rhs[right] {
            left += 1
        } else {
            right += 1
        }
    }
    return 2 * Double(shared) / Double(lhs.count + rhs.count)
}
