import FlowDeltaCore
import FlowDeltaParse
import Foundation

/// Node, edge and label helpers for lowering Swift statements.
extension SwiftFlowLowering {
    mutating func appendDeferredExecutions(
        to exits: [SwiftPendingExit],
        defers: [SyntaxNode],
        reason: String
    ) throws -> [SwiftPendingExit] {
        guard !defers.isEmpty else { return exits }
        var result: [SwiftPendingExit] = []
        for pending in exits {
            var previous = pending
            for deferred in defers.reversed() {
                let id = StableID(
                    namespace: "flow",
                    components: [entity.id.rawValue, deferred.id.rawValue, reason, previous.nodeID.rawValue]
                )
                let node = FlowNode(
                    id: id,
                    kind: .deferBlock,
                    label: "defer \(compactLabel(deferred.text))",
                    sourceRanges: [deferred.range],
                    syntaxIDs: [deferred.id],
                    sourceOrder: nextOrder(),
                    synthesis: FlowNodeSynthesis(role: FlowNodeSynthesis.deferCopy, ownerSyntaxID: deferred.id)
                )
                try appendNode(node)
                try appendEdge(
                    source: previous.nodeID,
                    target: node.id,
                    kind: .deferredFlow,
                    label: reason
                )
                previous = .fallthrough(node.id)
            }
            result.append(previous)
        }
        return result
    }

    mutating func sourceNode(
        _ syntax: SyntaxNode,
        kind: FlowNodeKind,
        label: String
    ) throws -> FlowNode {
        let node = FlowNode(
            id: StableID(namespace: "flow", components: [entity.id.rawValue, syntax.id.rawValue, kind.rawValue]),
            kind: kind,
            label: label,
            sourceRanges: [syntax.range],
            syntaxIDs: [syntax.id],
            sourceOrder: nextOrder()
        )
        try appendNode(node)
        return node
    }

    /// A decision, case or catch node of `construct` that compares and reads only its header (see
    /// ``FlowHeaderSyntax``); `label` receives the header's text. Its ID is the one `sourceNode` gives `construct`.
    mutating func headerNode(
        _ construct: SyntaxNode,
        kind: FlowNodeKind,
        label: (_ header: String) -> String
    ) throws -> FlowNode {
        let header = FlowHeaderSyntax.roots(of: construct, language: .swift)
        let roots = header.isEmpty ? [construct] : header
        let text = header.isEmpty ? construct.text : FlowHeaderSyntax.text(of: roots, in: construct)
        let node = FlowNode(
            id: StableID(namespace: "flow", components: [entity.id.rawValue, construct.id.rawValue, kind.rawValue]),
            kind: kind,
            label: compactLabel(label(compactLabel(text))),
            sourceRanges: FlowHeaderSyntax.ranges(of: roots, in: construct),
            syntaxIDs: FlowHeaderSyntax.syntaxIDs(of: header, in: construct, language: .swift),
            sourceOrder: nextOrder()
        )
        try appendNode(node)
        return node
    }

    /// A node `syntax` needs that holds no statement of its own. `role` keeps the node's ID as it was before roles
    /// were recorded; `synthesis` is its role in the shared vocabulary.
    mutating func syntheticNode(
        role: String,
        synthesis: String,
        near syntax: SyntaxNode,
        label: String
    ) throws -> FlowNode {
        let node = FlowNode(
            id: StableID(namespace: "flow", components: [entity.id.rawValue, syntax.id.rawValue, role]),
            kind: .basicBlock,
            label: label,
            sourceOrder: nextOrder(),
            synthesis: FlowNodeSynthesis(role: synthesis, ownerSyntaxID: syntax.id)
        )
        try appendNode(node)
        return node
    }

    mutating func appendNode(_ node: FlowNode) throws {
        guard nodes.count < limits.maximumFlowNodesPerFunction else {
            throw ControlFlowBuilderError.nodeLimitExceeded(limit: limits.maximumFlowNodesPerFunction)
        }
        if !nodes.contains(where: { $0.id == node.id }) {
            nodes.append(node)
        }
    }

    mutating func connect(_ incoming: [SwiftPendingExit], to target: StableID) throws {
        for pending in incoming {
            try appendEdge(
                source: pending.nodeID,
                target: target,
                kind: pending.edgeKind,
                label: pending.label
            )
        }
    }

    mutating func appendEdge(source: StableID, target: StableID, kind: FlowEdgeKind, label: String?) throws {
        guard edges.count < limits.maximumFlowEdgesPerFunction else {
            throw ControlFlowBuilderError.edgeLimitExceeded(limit: limits.maximumFlowEdgesPerFunction)
        }
        let edge = FlowEdge(source: source, target: target, kind: kind, label: label)
        if !edges.contains(where: { $0.id == edge.id }) {
            edges.append(edge)
        }
    }

    mutating func nextOrder() -> Int {
        defer { sourceOrder += 1 }
        return sourceOrder
    }

    /// The statements of a block, leaving out comments of every kind, such as `/* … */`.
    func statements(in node: SyntaxNode) -> [SyntaxNode] {
        if node.kind == "statements" {
            return node.children.filter { $0.isNamed && !Self.commentKinds.contains($0.kind) }
        }
        if let statements = node.children.first(where: { $0.kind == "statements" }) {
            return self.statements(in: statements)
        }
        return node.children.filter { $0.isNamed && !Self.commentKinds.contains($0.kind) }
    }

    static let commentKinds = LanguageProfile.profile(for: .swift).noise.commentKinds

    /// A `for` loop's label names its sequence, as in `for items`.
    func sequenceLabel(_ node: SyntaxNode) -> String {
        let values = node.children.filter { $0.fieldName == "collection" }
        if !values.isEmpty {
            return compactLabel(values.map(\.text).joined(separator: ", "))
        }
        let firstLine = node.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? node.text
        return compactLabel(firstLine)
    }

    func compactLabel(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        return collapsed.count > 120 ? String(collapsed.prefix(117)) + "…" : collapsed
    }

    func containsPlainTry(_ text: String) -> Bool {
        text.range(of: #"\btry\s"#, options: .regularExpression) != nil
            && text.range(of: #"\btry[!?]"#, options: .regularExpression) == nil
    }
}
