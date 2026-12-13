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
        walkInPreorder { node, _ in
            result.append(node)
            return true
        }
        return result
    }

    /// The number of nodes on the longest path from the node down to a leaf, counting both.
    public var height: Int {
        var height = 0
        walkInPreorder { _, depth in
            height = max(height, depth)
            return true
        }
        return height
    }

    /// The trimmed text of each leaf in source order, leaving out empty leaves and comments.
    public var normalizedTokens: [String] {
        var tokens: [String] = []
        walkInPreorder { node, _ in
            if node.children.isEmpty, node.kind != "comment" {
                let token = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty {
                    tokens.append(token)
                }
            }
            return true
        }
        return tokens
    }

    /// Opaque Rust macro syntax can observe comments and token spacing, including punctuation adjacency.
    package var opaqueRustMacroText: String? {
        Self.opaqueRustMacroKinds.contains(kind) ? text : nil
    }

    package static let opaqueRustMacroKinds: Set<String> = ["token_tree", "token_tree_pattern", "macro_definition"]

    /// A digest of the node's kinds, text and shape. Opaque macro syntax contributes its exact source text.
    /// Elsewhere comments and whitespace between tokens are ignored.
    ///
    /// A leaf contributes its kind and `structuralLeafText`; an inner node its kind, its children's digests and,
    /// when there is any, its `uncoveredTextLabel`.
    public var structuralDigest: String {
        // One frame per node on the path from this node down to the one being digested, holding that node's
        // children's digests so far; the number of digests is the index of the child to digest next.
        var frames = [DigestFrame(siblings: [self], index: 0)]
        while true {
            let top = frames.count - 1
            let children = frames[top].siblings[frames[top].index].children
            let next = frames[top].childDigests.count
            if next < children.count {
                frames.append(DigestFrame(siblings: children, index: next))
                continue
            }
            let finished = frames.removeLast()
            let digest = finished.siblings[finished.index].combinedDigest(childDigests: finished.childDigests)
            guard let parent = frames.indices.last else { return digest }
            frames[parent].childDigests.append(digest)
        }
    }

    /// The node's structural digest from its children's, in order: the one formula behind `structuralDigest` and
    /// `SyntaxDigestIndex`.
    public func combinedDigest(childDigests: [String]) -> String {
        let body = if let opaqueRustMacroText {
            "\(kind):\(opaqueRustMacroText)"
        } else if children.isEmpty {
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
        var found: SyntaxNode?
        walkInPreorder { node, _ in
            if node.kind == kind {
                found = node
                return false
            }
            return true
        }
        return found
    }

    /// Whether this node or any of its descendants matches the predicate.
    package func containsDescendant(where matches: (SyntaxNode) -> Bool) -> Bool {
        var found = false
        walkInPreorder { node, _ in
            found = matches(node)
            return !found
        }
        return found
    }

    /// Calls `visit` with each node of the subtree in preorder and its depth, this node's being 1, until `visit`
    /// returns false. The walk keeps its place in each level's children rather than recursing or copying nodes.
    func walkInPreorder(_ visit: (SyntaxNode, Int) -> Bool) {
        var levels = [ChildCursor(siblings: [self])]
        while let top = levels.indices.last {
            let index = levels[top].next
            guard index < levels[top].siblings.count else {
                levels.removeLast()
                continue
            }
            levels[top].next += 1
            guard visit(levels[top].siblings[index], levels.count) else { return }
            let children = levels[top].siblings[index].children
            if !children.isEmpty {
                levels.append(ChildCursor(siblings: children))
            }
        }
    }
}

/// A walk's place among the children of one node: the children, and the index of the next one to visit.
private struct ChildCursor {
    let siblings: [SyntaxNode]
    var next = 0
}

/// A node whose structural digest is being computed: `siblings[index]`, and its children's digests so far.
private struct DigestFrame {
    let siblings: [SyntaxNode]
    let index: Int
    var childDigests: [String] = []

    init(siblings: [SyntaxNode], index: Int) {
        self.siblings = siblings
        self.index = index
        childDigests.reserveCapacity(siblings[index].children.count)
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
