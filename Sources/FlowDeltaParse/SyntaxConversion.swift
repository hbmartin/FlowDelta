import FlowDeltaCore
import Foundation
import SwiftTreeSitter

/// Converts a tree-sitter tree into `SyntaxNode`s with an explicit stack rather than recursion, so no input can
/// overflow the thread's stack here, and refuses a tree with more nodes, or deeper nesting, than the analysis allows.
///
/// Nodes are visited in pre-order, so a tree over both limits fails on whichever its pre-order reaches first. A node
/// is built once all its children are, which happens only after every node of the tree passed both checks up to it:
/// an over-deep tree fails before any of its long, deeply nested node texts is copied.
struct SyntaxConversion {
    let path: String
    let index: SourceIndex
    let nodeLimit: Int
    let depthLimit: Int
    /// Wrapper kinds whose children take their place, as if the grammar had kept them hidden, such as Go 0.25's
    /// `statement_list`. A flattened node is neither counted nor nested, and its children keep their own fields.
    var flattenedKinds: Set<String> = []
    /// Kinds converted to leaves of another kind, such as Rust's `line_comment`, whose doc-comment parts would
    /// otherwise be tokens, read as the `comment` leaves of the other grammars.
    var leafKinds: [String: String] = [:]
    private(set) var nodeCount = 0
    private(set) var errorCount = 0

    /// The converted tree at `root`.
    mutating func convert(_ root: Node) throws -> SyntaxNode {
        try visit(root, depth: 1)
        var pending = [PendingSyntaxNode(
            node: root, fieldName: nil, ancestry: [], flattening: flattenedKinds, leaves: leafKinds
        )]
        while true {
            let top = pending.count - 1
            let childIndex = pending[top].nextChildIndex
            guard childIndex < pending[top].entries.count else {
                let built = makeNode(pending.removeLast())
                guard let parent = pending.indices.last else { return built }
                pending[parent].children.append(built)
                continue
            }
            pending[top].nextChildIndex += 1
            let entry = pending[top].entries[childIndex]
            try visit(entry.node, depth: pending.count + 1)
            pending.append(PendingSyntaxNode(
                node: entry.node,
                fieldName: entry.fieldName,
                ancestry: pending[top].ancestry + [childIndex],
                flattening: flattenedKinds,
                leaves: leafKinds
            ))
        }
    }

    /// Counts `node`, at `depth` with the root at depth 1, against the limits.
    private mutating func visit(_ node: Node, depth: Int) throws {
        nodeCount += 1
        guard nodeCount <= nodeLimit else {
            throw SourceSyntaxParserError.nodeLimitExceeded(limit: nodeLimit)
        }
        guard depth <= depthLimit else {
            throw SourceSyntaxParserError.nestingLimitExceeded(limit: depthLimit)
        }
        if node.hasError || node.isMissing {
            errorCount += 1
        }
    }

    /// The syntax node for a tree-sitter node whose children are all built.
    private func makeNode(_ pending: PendingSyntaxNode) -> SyntaxNode {
        let node = pending.node
        let children = pending.children
        let rawKind = node.nodeType ?? "unknown"
        let rawText = index.substring(node.range)
        // tree-sitter-swift 0.7.3 parses `defer { ... }` as a call expression
        // whose callee is the identifier "defer". Promote that unambiguous
        // grammar gap (and its error-recovery form) into FlowDelta's IR.
        let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDeferCall = rawKind == "call_expression"
            && children.first(where: { $0.kind == "simple_identifier" })?.text == "defer"
        let isRecoveredDefer = rawKind == "ERROR" && trimmedText.hasPrefix("defer")
        let kind = isDeferCall || isRecoveredDefer ? "defer_statement" : leafKinds[rawKind] ?? rawKind
        let range = index.sourceRange(node.range)
        return SyntaxNode(
            id: StableID(
                namespace: "syntax",
                components: [
                    path,
                    kind,
                    String(range.start.utf16Offset),
                    String(range.end.utf16Offset),
                    pending.fieldName ?? "",
                    pending.ancestry.map(String.init).joined(separator: ".")
                ]
            ),
            kind: kind,
            fieldName: pending.fieldName,
            range: range,
            text: rawText,
            isNamed: node.isNamed,
            isMissing: node.isMissing,
            hasError: node.hasError,
            children: children
        )
    }
}

/// A tree-sitter node whose children are being converted, and the children converted so far.
private struct PendingSyntaxNode {
    typealias Entry = (node: Node, fieldName: String?)

    let node: Node
    let fieldName: String?
    /// The child indices from the root down to the node.
    let ancestry: [Int]
    /// The node's children with each flattened wrapper replaced by its own children, in order.
    let entries: [Entry]
    var nextChildIndex = 0
    var children: [SyntaxNode] = []

    init(
        node: Node,
        fieldName: String?,
        ancestry: [Int],
        flattening flattenedKinds: Set<String>,
        leaves leafKinds: [String: String]
    ) {
        self.node = node
        self.fieldName = fieldName
        self.ancestry = ancestry
        let isLeaf = !leafKinds.isEmpty && node.nodeType.map { leafKinds[$0] != nil } == true
        entries = isLeaf ? [] : Self.entries(of: node, flattening: flattenedKinds)
        children.reserveCapacity(entries.count)
    }

    /// The children of `node`, splicing in the children of each one whose kind is flattened. A wrapper inside a
    /// wrapper is spliced too, with an explicit stack.
    private static func entries(of node: Node, flattening flattenedKinds: Set<String>) -> [Entry] {
        var result: [Entry] = []
        var pending: [(parent: Node, next: Int)] = [(node, 0)]
        while let top = pending.indices.last {
            let (parent, index) = pending[top]
            guard index < parent.childCount else {
                pending.removeLast()
                continue
            }
            pending[top].next += 1
            guard let child = parent.child(at: index) else { continue }
            if !flattenedKinds.isEmpty, let kind = child.nodeType, flattenedKinds.contains(kind) {
                pending.append((child, 0))
            } else {
                result.append((child, parent.fieldNameForChild(at: index)))
            }
        }
        return result
    }
}
