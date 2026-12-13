import FlowDeltaCore
import FlowDeltaParse

/// Node, edge and label helpers for lowering statements with a language profile.
extension GenericControlFlowBuilder {
    mutating func sourceNode(
        _ syntax: SyntaxNode,
        kind: FlowNodeKind,
        label: String,
        ranges: [SourceRange]? = nil
    ) throws -> FlowNode {
        let node = FlowNode(
            id: StableID(namespace: "flow", components: [entity.id.rawValue, syntax.id.rawValue, kind.rawValue]),
            kind: kind,
            label: label,
            sourceRanges: ranges ?? [syntax.range],
            syntaxIDs: [syntax.id],
            sourceOrder: nextOrder()
        )
        try appendNode(node)
        return node
    }

    /// A decision, case or catch node of `construct` that compares and reads only its header (see
    /// ``FlowHeaderSyntax``). Its ID comes from `anchor`, as it did before nodes carried headers; `label` receives the
    /// header's text, and `ranges` replaces the header's ranges.
    mutating func headerNode(
        _ construct: SyntaxNode,
        anchor: SyntaxNode? = nil,
        kind: FlowNodeKind,
        ranges: [SourceRange]? = nil,
        roots explicitRoots: [SyntaxNode]? = nil,
        label: (_ header: String, _ roots: [SyntaxNode]) -> String
    ) throws -> FlowNode {
        let header = explicitRoots ?? FlowHeaderSyntax.roots(of: construct, language: profile.language)
        let roots = header.isEmpty ? [construct] : header
        let text = header.isEmpty ? construct.text : FlowHeaderSyntax.text(of: roots, in: construct)
        let identity = anchor ?? construct
        let node = FlowNode(
            id: StableID(namespace: "flow", components: [entity.id.rawValue, identity.id.rawValue, kind.rawValue]),
            kind: kind,
            label: label(compact(text), roots),
            sourceRanges: ranges ?? FlowHeaderSyntax.ranges(of: roots, in: construct),
            syntaxIDs: FlowHeaderSyntax.syntaxIDs(of: header, in: construct, language: profile.language),
            sourceOrder: nextOrder()
        )
        try appendNode(node)
        return node
    }

    /// A node `syntax` needs that holds no statement of its own, optionally with ranges a review navigates to.
    mutating func syntheticNode(
        role: SyntheticFlowRole,
        near syntax: SyntaxNode,
        label: String,
        ranges: [SourceRange] = []
    ) throws -> FlowNode {
        let node = FlowNode(
            id: role.nodeID(entity: entity.id, syntax: syntax.id),
            kind: .basicBlock,
            label: label,
            sourceRanges: ranges,
            sourceOrder: nextOrder(),
            synthesis: FlowNodeSynthesis(role: role.synthesis, ownerSyntaxID: syntax.id)
        )
        try appendNode(node)
        return node
    }

    mutating func connect(_ incoming: [GenericPendingExit], to target: StableID) throws {
        for exit in incoming {
            try appendEdge(source: exit.nodeID, target: target, kind: exit.edgeKind, label: exit.label)
        }
    }

    mutating func appendNode(_ node: FlowNode) throws {
        guard nodes.count < limits.maximumFlowNodesPerFunction else {
            throw ControlFlowBuilderError.nodeLimitExceeded(limit: limits.maximumFlowNodesPerFunction)
        }
        if !nodes.contains(where: { $0.id == node.id }) {
            nodes.append(node)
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

    func compact(_ value: String) -> String {
        let compacted = value
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return compacted.count > 88 ? String(compacted.prefix(85)) + "…" : compacted
    }

    func directSwitchCases(in statement: SyntaxNode) -> [SyntaxNode] {
        let caseKinds = profile.caseKinds.union([
            "switch_case", "switch_default", "case_clause", "default_clause", "expression_case", "type_case",
            "communication_case", "default_case"
        ])
        func collect(_ node: SyntaxNode) -> [SyntaxNode] {
            var result: [SyntaxNode] = []
            for child in node.children {
                if caseKinds.contains(child.kind) {
                    result.append(child)
                } else if !profile.switchKinds.contains(child.kind) {
                    result.append(contentsOf: collect(child))
                }
            }
            return result
        }
        return collect(statement)
    }

    func switchStatements(in branch: SyntaxNode) -> [SyntaxNode] {
        if profile.caseKinds.contains(branch.kind), let value = branch.firstChild(fieldName: "value") {
            // A Rust match arm's value is a block or one expression.
            return profile.statementContainers.contains(value.kind) ? statements(in: value) : [value]
        }
        if let container = branch.children.first(where: { profile.statementContainers.contains($0.kind) }) {
            return statements(in: container)
        }
        return branch.children.filter { child in
            child.isNamed
                && !isComment(child)
                && child.fieldName != "value"
                && child.fieldName != "condition"
                && child.fieldName != "pattern"
        }
    }
}
