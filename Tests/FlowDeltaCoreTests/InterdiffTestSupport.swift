import FlowDeltaCore

/// Small entities, graphs and deltas for the interdiff tests. A node's ID is its name and it sits on its own
/// zero-based line.
enum InterdiffFixture {
    static func location(line: Int) -> SourceLocation {
        SourceLocation(utf8Offset: line * 100, utf16Offset: line * 100, line: line, utf16Column: 0)
    }

    static func range(line: Int) -> SourceRange {
        SourceRange(start: location(line: line), end: location(line: line + 1))
    }

    static func entity(
        _ name: String,
        revision: String,
        path: String = "Sources/Cart.swift",
        qualifiedName: String? = nil,
        body: String? = nil
    ) -> SourceEntity {
        SourceEntity(
            id: StableID(rawValue: "\(revision).\(name)"),
            kind: .function,
            name: name,
            qualifiedName: qualifiedName ?? "\(name)()",
            path: path,
            range: range(line: 0),
            body: SyntaxNode(
                id: StableID(rawValue: "\(revision).\(name).body"),
                kind: "block",
                range: range(line: 0),
                text: body ?? name
            )
        )
    }

    static func node(_ id: String, label: String? = nil, line: Int = 1, kind: FlowNodeKind = .basicBlock) -> FlowNode {
        FlowNode(
            id: StableID(rawValue: id),
            kind: kind,
            label: label ?? id,
            sourceRanges: [range(line: line)],
            sourceOrder: line
        )
    }

    static func exit(_ id: String) -> FlowNode {
        FlowNode(id: StableID(rawValue: id), kind: .exit, label: "exit", sourceOrder: 1000)
    }

    /// A node delta whose ID joins its sides' IDs.
    static func delta(
        _ old: FlowNode?,
        _ new: FlowNode?,
        _ state: DeltaState,
        noise: FlowNoiseLevel? = nil
    ) -> FlowNodeDelta {
        FlowNodeDelta(
            id: StableID(rawValue: "\(old?.id.rawValue ?? "-")>\(new?.id.rawValue ?? "-")"),
            old: old,
            new: new,
            state: state,
            noise: noise
        )
    }

    static func edge(_ source: FlowNode, _ target: FlowNode) -> FlowEdge {
        FlowEdge(source: source.id, target: target.id, kind: .fallthrough)
    }

    static func function(
        _ change: EntityChange,
        nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta] = []
    ) -> FunctionFlowDelta {
        FunctionFlowDelta(
            id: StableID(rawValue: "function.\(change.entityID?.rawValue ?? "none")"),
            entityChange: change,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: nodes,
            edges: edges
        )
    }

    static func source(_ change: EntityChange, nodes: [FlowNodeDelta] = []) -> FlowInterdiffSource {
        FlowInterdiffSource(change: change, function: function(change, nodes: nodes))
    }

    static func modified(_ old: SourceEntity?, _ new: SourceEntity?) -> EntityChange {
        let kind: EntityChangeKind = switch (old, new) {
        case (nil, _): .added
        case (_, nil): .removed
        default: .modified
        }
        return EntityChange(kind: kind, old: old, new: new, confidence: nil)
    }
}
