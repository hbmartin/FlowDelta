import Foundation

public struct SyntaxNode: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let kind: String
    public let fieldName: String?
    public let range: SourceRange
    public let text: String
    public let isNamed: Bool
    public let isMissing: Bool
    public let hasError: Bool
    public let children: [SyntaxNode]

    public init(
        id: StableID,
        kind: String,
        fieldName: String? = nil,
        range: SourceRange,
        text: String,
        isNamed: Bool = true,
        isMissing: Bool = false,
        hasError: Bool = false,
        children: [SyntaxNode] = []
    ) {
        self.id = id
        self.kind = kind
        self.fieldName = fieldName
        self.range = range
        self.text = text
        self.isNamed = isNamed
        self.isMissing = isMissing
        self.hasError = hasError
        self.children = children
    }

    /// The node and every node below it, in preorder.
    public var descendants: [SyntaxNode] {
        var result: [SyntaxNode] = []
        var pending = [self]
        while let node = pending.popLast() {
            result.append(node)
            pending.append(contentsOf: node.children.reversed())
        }
        return result
    }

    /// The number of nodes on the longest path from the node down to a leaf, counting both.
    public var height: Int {
        var height = 0
        var pending = [(node: self, depth: 1)]
        while let (node, depth) = pending.popLast() {
            height = max(height, depth)
            pending.append(contentsOf: node.children.map { ($0, depth + 1) })
        }
        return height
    }

    /// The trimmed text of each leaf in source order, leaving out empty leaves and comments.
    public var normalizedTokens: [String] {
        descendants.compactMap { node in
            guard node.children.isEmpty else { return nil }
            let token = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return token.isEmpty || node.kind == "comment" ? nil : token
        }
    }

    /// A digest of the node's kinds, text and shape. Two subtrees with equal digests differ at most in whitespace
    /// between tokens and the text of `comment` nodes.
    ///
    /// A leaf contributes its kind and `structuralLeafText`; an inner node its kind, its children's digests and,
    /// when there is any, its `uncoveredTextLabel`.
    public var structuralDigest: String {
        var nodes: [SyntaxNode] = []
        var parents: [Int] = []
        var pending = [(node: self, parent: -1)]
        while let (node, parent) = pending.popLast() {
            let position = nodes.count
            nodes.append(node)
            parents.append(parent)
            pending.append(contentsOf: node.children.reversed().map { ($0, position) })
        }
        // A reversed preorder reaches every node after all of its descendants and a node's children last to first.
        var childDigests = [[String]](repeating: [], count: nodes.count)
        var digest = ""
        for position in nodes.indices.reversed() {
            digest = nodes[position].combinedDigest(childDigests: childDigests[position].reversed())
            childDigests[position] = []
            if parents[position] >= 0 {
                childDigests[parents[position]].append(digest)
            }
        }
        return digest
    }

    /// The node's structural digest from its children's, in order: the one formula behind `structuralDigest` and
    /// `SyntaxDigestIndex`.
    public func combinedDigest(childDigests: [String]) -> String {
        let body = if children.isEmpty {
            "\(kind):\(structuralLeafText)"
        } else {
            "\(kind)[\(childDigests.joined(separator: ","))]\(uncoveredTextLabel ?? "")"
        }
        return StableDigest.hex(body)
    }

    /// The text a leaf contributes to its digest: named leaves such as string contents keep their whitespace, with
    /// each `\r\n` read as `\n` as the languages read their literals; anonymous tokens are trimmed and comments
    /// contribute nothing.
    public var structuralLeafText: String {
        if kind == "comment" {
            ""
        } else if isNamed {
            Self.unifyingLineBreaks(text)
        } else {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public func firstChild(fieldName: String) -> SyntaxNode? {
        children.first { $0.fieldName == fieldName }
    }

    /// The first node of this kind in preorder, the node itself included.
    public func firstDescendant(kind: String) -> SyntaxNode? {
        var pending = [self]
        while let node = pending.popLast() {
            if node.kind == kind {
                return node
            }
            pending.append(contentsOf: node.children.reversed())
        }
        return nil
    }
}

public struct SyntaxTree: Codable, Hashable, Sendable {
    public let snapshot: SourceSnapshot
    public let root: SyntaxNode
    public let errorCount: Int

    public init(snapshot: SourceSnapshot, root: SyntaxNode, errorCount: Int) {
        self.snapshot = snapshot
        self.root = root
        self.errorCount = errorCount
    }
}
