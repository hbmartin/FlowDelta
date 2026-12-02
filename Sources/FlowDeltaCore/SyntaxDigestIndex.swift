import Foundation

/// The structural digest of every node of a syntax tree, computed in one O(n) pass without recursion.
///
/// `SyntaxNode.structuralDigest` recomputes a node's whole subtree on every call, so reading it for every node of a
/// tree costs time proportional to the tree's size times its depth. Each digest here equals that property's value.
/// Nodes are numbered in preorder: the root is 0 and a node's descendants are the `sizes[n] - 1` positions after it.
public struct SyntaxDigestIndex: Hashable, Sendable {
    /// The node IDs, in preorder.
    public let ids: [StableID]
    /// Each node's structural digest, in preorder.
    public let digests: [String]
    /// The number of nodes in each node's subtree, counting the node itself, in preorder.
    public let sizes: [Int]
    /// The first preorder position of each node ID.
    private let positions: [StableID: Int]

    public init(_ root: SyntaxNode) {
        var nodes: [SyntaxNode] = []
        var parents: [Int] = []
        var pending: [(node: SyntaxNode, parent: Int)] = [(root, -1)]
        while let (node, parent) = pending.popLast() {
            let position = nodes.count
            nodes.append(node)
            parents.append(parent)
            pending.append(contentsOf: node.children.reversed().map { ($0, position) })
        }

        // A reversed preorder visits every child before its parent, and a parent's children last to first.
        var digests = [String](repeating: "", count: nodes.count)
        var sizes = [Int](repeating: 1, count: nodes.count)
        var childDigests = [[String]](repeating: [], count: nodes.count)
        for position in nodes.indices.reversed() {
            let node = nodes[position]
            let digest = if node.children.isEmpty {
                StableDigest.hex("\(node.kind):\(Self.leafLabel(of: node))")
            } else {
                StableDigest.hex("\(node.kind)[\(childDigests[position].reversed().joined(separator: ","))]")
            }
            childDigests[position] = []
            digests[position] = digest
            let parent = parents[position]
            if parent >= 0 {
                childDigests[parent].append(digest)
                sizes[parent] += sizes[position]
            }
        }

        var positions: [StableID: Int] = [:]
        for (position, node) in nodes.enumerated() where positions[node.id] == nil {
            positions[node.id] = position
        }
        ids = nodes.map(\.id)
        self.digests = digests
        self.sizes = sizes
        self.positions = positions
    }

    /// The number of nodes in the tree.
    public var count: Int {
        ids.count
    }

    /// The root's structural digest.
    public var rootDigest: String {
        digests[0]
    }

    /// The preorder position of the first node with this ID.
    public func position(of id: StableID) -> Int? {
        positions[id]
    }

    /// The structural digest of the first node with this ID.
    public func digest(of id: StableID) -> String? {
        positions[id].map { digests[$0] }
    }

    /// The text a leaf contributes, as `SyntaxNode.structuralDigest` reads it: named leaves keep their whitespace,
    /// anonymous tokens are trimmed and comments contribute nothing.
    private static func leafLabel(of leaf: SyntaxNode) -> String {
        if leaf.kind == "comment" {
            ""
        } else if leaf.isNamed {
            leaf.text
        } else {
            leaf.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
