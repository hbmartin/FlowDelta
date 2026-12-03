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

    public var descendants: [SyntaxNode] {
        [self] + children.flatMap(\.descendants)
    }

    public var height: Int {
        1 + (children.map(\.height).max() ?? 0)
    }

    public var normalizedTokens: [String] {
        if children.isEmpty {
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return token.isEmpty || kind == "comment" ? [] : [token]
        }
        return children.flatMap(\.normalizedTokens)
    }

    /// A digest of the node's kinds, text and shape. Two subtrees with equal digests differ at most in whitespace
    /// between tokens and the text of `comment` nodes.
    ///
    /// A leaf contributes its kind and `structuralLeafText`; an inner node its kind, its children's digests and,
    /// when there is any, its `uncoveredTextLabel`.
    public var structuralDigest: String {
        combinedDigest(childDigests: children.map(\.structuralDigest))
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

    public func firstDescendant(kind: String) -> SyntaxNode? {
        if self.kind == kind {
            return self
        }
        return children.lazy.compactMap { $0.firstDescendant(kind: kind) }.first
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
