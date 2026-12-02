import FlowDeltaCore

/// Reports with source lines, for the interop exporters (SARIF, affected ranges, CodeQL, scoped Mermaid and PR
/// comments). Lines are 0-based, as `SourceLocation.line` is.
enum InteropFixture {
    /// Line `first` from column 4 to column 20 of line `last` (default `first`).
    static func range(_ first: Int, _ last: Int? = nil) -> SourceRange {
        SourceRange(start: location(line: first, column: 4), end: location(line: last ?? first, column: 20))
    }

    static func location(line: Int, column: Int) -> SourceLocation {
        SourceLocation(
            utf8Offset: line * 100 + column,
            utf16Offset: line * 100 + column,
            line: line,
            utf16Column: column
        )
    }

    /// A declaration on `lines`, a function unless `kind` says otherwise, with the ID `entity.<id or name>`. Only
    /// callables have `()` in their qualified names.
    static func entity(
        _ name: String,
        path: String = "Sources/A.swift",
        lines: ClosedRange<Int>,
        kind: EntityKind = .function,
        id: String? = nil
    ) -> SourceEntity {
        SourceEntity(
            id: StableID(rawValue: "entity.\(id ?? name)"),
            kind: kind,
            name: name,
            qualifiedName: kind == .function ? "\(name)()" : name,
            path: path,
            range: range(lines.lowerBound, lines.upperBound),
            body: SyntaxNode(
                id: StableID(rawValue: "body.\(name)"),
                kind: "statements",
                range: range(lines.lowerBound, lines.upperBound),
                text: ""
            )
        )
    }

    /// An entity change whose base and target are `old` and `new`; its kind follows from which exist.
    static func change(old: SourceEntity?, new: SourceEntity?, kind: EntityChangeKind? = nil) -> EntityChange {
        EntityChange(
            kind: kind ?? (old == nil ? .added : new == nil ? .removed : .modified),
            old: old,
            new: new,
            confidence: nil
        )
    }

    /// A node delta in `state`. The target node is on `line` and the base node on `oldLine` (default `line`); a
    /// removed node has only the base node, on `line`. A nil line gives the node no source range. An affected node
    /// names its triggers.
    static func node(
        _ id: String,
        _ state: DeltaState,
        line: Int?,
        oldLine: Int? = nil,
        label: String? = nil,
        kind: FlowNodeKind = .basicBlock,
        noise: FlowNoiseLevel? = nil,
        triggers: [String] = [],
        basis: AffectedBasis = .control
    ) -> FlowNodeDelta {
        func flowNode(_ side: String, _ line: Int?) -> FlowNode {
            FlowNode(
                id: StableID(rawValue: "\(side).\(id)"),
                kind: kind,
                label: label ?? id,
                sourceRanges: line.map { [range($0)] } ?? [],
                sourceOrder: line ?? 0
            )
        }
        return FlowNodeDelta(
            id: StableID(rawValue: id),
            old: state == .added ? nil : flowNode("old", state == .removed ? line : oldLine ?? line),
            new: state == .removed ? nil : flowNode("new", line),
            state: state,
            causality: triggers.map {
                CausalityLink(
                    triggerID: StableID(rawValue: $0),
                    affectedID: StableID(rawValue: id),
                    basis: basis,
                    explanation: ""
                )
            },
            noise: noise
        )
    }

    /// A control edge between node deltas `source` and `target`, on the sides its state gives it.
    static func edge(
        _ source: String,
        _ target: String,
        _ state: DeltaState = .retained,
        kind: FlowEdgeKind = .fallthrough
    ) -> FlowEdgeDelta {
        func flowEdge(_ side: String) -> FlowEdge {
            FlowEdge(
                source: StableID(rawValue: "\(side).\(source)"),
                target: StableID(rawValue: "\(side).\(target)"),
                kind: kind
            )
        }
        return FlowEdgeDelta(
            id: StableID(rawValue: "edge.\(source).\(target)"),
            old: state == .added ? nil : flowEdge("old"),
            new: state == .removed ? nil : flowEdge("new"),
            state: state
        )
    }

    static func function(
        _ change: EntityChange,
        nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta] = [],
        classifications: [FlowChangeClassification] = []
    ) -> FunctionFlowDelta {
        FunctionFlowDelta(
            id: StableID(rawValue: "function.\(change.entityID?.rawValue ?? "")"),
            entityChange: change,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: nodes,
            edges: edges,
            classifications: classifications
        )
    }

    /// A report with one file per path the changes name, in path order.
    static func report(
        _ changes: [EntityChange],
        functions: [FunctionFlowDelta] = [],
        concerns: [FlowConcern]? = nil
    ) -> RevisionFlowDeltaReport {
        let changesByPath = Dictionary(grouping: changes) { ($0.new ?? $0.old)?.path ?? "" }
        let functionsByPath = Dictionary(grouping: functions, by: \.path)
        let files = changesByPath.keys.sorted().map { path in
            let snapshot = SourceSnapshot(path: path, revision: RevisionIdentity("r"), language: .swift, text: "")
            return FileFlowDelta(
                comparison: FileComparison(old: snapshot, new: snapshot),
                entityChanges: changesByPath[path] ?? [],
                functionDeltas: functionsByPath[path] ?? []
            )
        }
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: files,
            concerns: concerns
        )
    }

    /// A file whose text was `old` in the base and is `new` in the target; nil for a side the file is missing from.
    static func file(
        _ path: String,
        language: SourceLanguage = .swift,
        old: String?,
        new: String?,
        diff: String? = nil,
        changes: [EntityChange] = [],
        functions: [FunctionFlowDelta] = []
    ) -> FileFlowDelta {
        func snapshot(_ text: String?, _ revision: String) -> SourceSnapshot? {
            text.map { SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: language, text: $0) }
        }
        return FileFlowDelta(
            comparison: FileComparison(old: snapshot(old, "base"), new: snapshot(new, "target"), unifiedDiff: diff),
            entityChanges: changes,
            functionDeltas: functions
        )
    }

    /// The report the checked-in default export goldens are rendered from (see `ReportExporterTests`).
    static func goldenReport() -> RevisionFlowDeltaReport {
        let range = SourceRange(
            start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
            end: SourceLocation(utf8Offset: 5, utf16Offset: 5, line: 0, utf16Column: 5)
        )
        let syntax = SyntaxNode(id: StableID(rawValue: "syntax"), kind: "statements", range: range, text: "if x")
        let entity = SourceEntity(
            id: StableID(rawValue: "entity"),
            kind: .function,
            name: "review",
            qualifiedName: "review(\"quoted\")",
            path: "Review.swift",
            range: range,
            body: syntax
        )
        let change = EntityChange(
            kind: .modified,
            old: entity,
            new: entity,
            confidence: MatchConfidence(tier: .exactName, score: 1)
        )
        let entry = FlowNode(id: StableID(rawValue: "entry"), kind: .entry, label: "Entry", sourceOrder: 0)
        let affected = FlowNode(
            id: StableID(rawValue: "affected"),
            kind: .basicBlock,
            label: "return value",
            sourceRanges: [range],
            sourceOrder: 1
        )
        let edge = FlowEdge(source: entry.id, target: affected.id, kind: .fallthrough)
        let graph = ControlFlowGraph(
            entityID: entity.id,
            nodes: [entry, affected],
            edges: [edge],
            entryID: entry.id,
            exitID: affected.id,
            errorExitID: affected.id
        )
        let entryDelta = FlowNodeDelta(id: StableID(rawValue: "node:raw"), old: entry, new: entry, state: .retained)
        let affectedDelta = FlowNodeDelta(
            id: StableID(rawValue: "node:affected"),
            old: affected,
            new: affected,
            state: .affected,
            causality: [
                CausalityLink(
                    triggerID: entryDelta.id,
                    affectedID: StableID(rawValue: "node:affected"),
                    basis: .control,
                    explanation: "Control context changed."
                ),
                CausalityLink(
                    triggerID: entryDelta.id,
                    affectedID: StableID(rawValue: "node:affected"),
                    basis: .data,
                    explanation: "Reaching definition changed."
                )
            ]
        )
        let dataEdge = DataFlowEdge(symbol: "value", definition: entry.id, use: affected.id)
        let function = FunctionFlowDelta(
            id: StableID(rawValue: "function"),
            entityChange: change,
            editScript: nil,
            oldGraph: graph,
            newGraph: graph,
            nodes: [entryDelta, affectedDelta],
            edges: [FlowEdgeDelta(id: StableID(rawValue: "edge-delta"), old: edge, new: edge, state: .retained)],
            dataFlow: FunctionDataFlowDelta(
                oldGraph: DataFlowGraph(entityID: entity.id, edges: [dataEdge]),
                newGraph: DataFlowGraph(entityID: entity.id, edges: [dataEdge]),
                edges: [DataFlowEdgeDelta(id: dataEdge.id, old: dataEdge, new: dataEdge, state: .retained)]
            )
        )
        let target = RevisionIdentity("target")
        let snapshot = SourceSnapshot(path: "Review.swift", revision: target, language: .swift, text: "if x")
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: target,
            files: [FileFlowDelta(
                comparison: FileComparison(old: snapshot, new: snapshot),
                entityChanges: [change],
                functionDeltas: [function]
            )]
        )
    }
}
