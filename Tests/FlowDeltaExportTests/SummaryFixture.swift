import FlowDeltaCore
import FlowDeltaExport
import XCTest

/// The reports `JSONSummaryTests` summarizes and reads back.
enum SummaryFixture {
    /// Every report fixture a summary must read back faithfully, by name.
    static func all() -> [(String, RevisionFlowDeltaReport)] {
        [
            ("detailed", detailedReport()),
            ("noisy", noisyReport()),
            ("rewrite", rewriteReport()),
            ("reordered", reorderedReport()),
            ("moved edge", modifiedEdgeReport(movesEdge: true)),
            ("relabeled edge", modifiedEdgeReport(movesEdge: false)),
            ("golden", InteropFixture.goldenReport())
        ]
    }

    /// The modified `run()`, whose header gained a parameter.
    private static func runChange() -> EntityChange {
        EntityChange(
            kind: .modified,
            old: header(InteropFixture.entity("run", lines: 1 ... 9), ["(", ")"]),
            new: header(InteropFixture.entity("run", lines: 1 ... 9), ["(", "x", ")"]),
            confidence: MatchConfidence(tier: .signature, score: 0.9)
        )
    }

    /// `run()`'s delta: every node state, retained and changed edges, changed data edges and graphs. The removed
    /// edge and the added data edge leave the retained entry node.
    private static func runFunction() -> FunctionFlowDelta {
        let entityID = StableID(rawValue: "entity.run")
        let modified = InteropFixture.node("modified", .modified, line: 3)
        let relabeled = FlowNodeDelta(
            id: modified.id,
            old: modified.old.map { FlowNode(
                id: $0.id,
                kind: .condition,
                label: "if x",
                sourceRanges: $0.sourceRanges,
                syntaxIDs: [StableID(rawValue: "syntax")],
                sourceOrder: 3
            ) },
            new: modified.new.map { FlowNode(
                id: $0.id,
                kind: .condition,
                label: "if y",
                sourceRanges: $0.sourceRanges,
                syntaxIDs: [StableID(rawValue: "syntax")],
                sourceOrder: 3
            ) },
            state: .modified
        )
        let nodes = [
            InteropFixture.node("entry", .retained, line: nil, kind: .entry),
            relabeled,
            InteropFixture.node("added", .added, line: 4),
            InteropFixture.node("removed", .removed, line: 5),
            InteropFixture.node("affected", .affected, line: 6, triggers: ["modified"], basis: .data)
        ]
        let oldDefinition = DataFlowEdge(
            symbol: "y",
            definition: StableID(rawValue: "old.modified"),
            use: StableID(rawValue: "old.affected")
        )
        let newDefinition = DataFlowEdge(
            symbol: "y",
            definition: StableID(rawValue: "new.modified"),
            use: StableID(rawValue: "new.affected")
        )
        let entryDefinition = DataFlowEdge(
            symbol: "x",
            definition: StableID(rawValue: "new.entry"),
            use: StableID(rawValue: "new.added")
        )
        let graph = ControlFlowGraph(
            entityID: entityID,
            nodes: nodes.compactMap(\.new),
            edges: [],
            entryID: StableID(rawValue: "new.entry"),
            exitID: StableID(rawValue: "new.entry"),
            errorExitID: StableID(rawValue: "new.entry")
        )
        return FunctionFlowDelta(
            id: StableID(rawValue: "function.run"),
            entityChange: runChange(),
            editScript: EditScript(mappings: [], operations: []),
            oldGraph: graph,
            newGraph: graph,
            nodes: nodes,
            edges: [
                InteropFixture.edge("entry", "modified"),
                InteropFixture.edge("entry", "removed", .removed),
                InteropFixture.edge("modified", "added", .added)
            ],
            dataFlow: FunctionDataFlowDelta(
                oldGraph: DataFlowGraph(entityID: entityID, edges: [oldDefinition]),
                newGraph: DataFlowGraph(entityID: entityID, edges: [newDefinition, entryDefinition]),
                edges: [
                    DataFlowEdgeDelta(id: newDefinition.id, old: oldDefinition, new: newDefinition, state: .modified),
                    DataFlowEdgeDelta(id: entryDefinition.id, old: nil, new: entryDefinition, state: .added)
                ]
            ),
            classifications: [.conditionChanged]
        )
    }

    /// One file with `run()`, an added function and an unchanged type, plus concerns, diagnostics, sources, a diff
    /// and a call graph.
    static func detailedReport() -> RevisionFlowDeltaReport {
        let change = runChange()
        let runID = StableID(rawValue: "entity.run")
        let added = InteropFixture.entity("helper", lines: 11 ... 12)
        let type = InteropFixture.entity("Model", lines: 14 ... 15, kind: .type)
        let snapshot = { (revision: String) in
            SourceSnapshot(path: "Sources/A.swift", revision: RevisionIdentity(revision), language: .swift, text: "x")
        }
        let file = FileFlowDelta(
            comparison: FileComparison(old: snapshot("base"), new: snapshot("target"), unifiedDiff: "@@ -1 +1 @@"),
            entityChanges: [
                change,
                InteropFixture.change(old: nil, new: added),
                EntityChange(kind: .unchanged, old: type, new: type, confidence: nil)
            ],
            functionDeltas: [runFunction()],
            diagnostics: [AnalysisDiagnostic(
                severity: .information,
                code: .unsupportedConstruct,
                message: "File note."
            )]
        )
        let callGraph = CallGraph(nodes: [CallGraphNode(id: runID, name: "run", state: .modified)], edges: [])
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [file],
            callGraph: callGraph,
            diagnostics: [AnalysisDiagnostic(severity: .warning, code: .partialParse, message: "Partial parse.")],
            concerns: [FlowConcern(
                id: StableID(rawValue: "concern"),
                kind: .behavioral,
                title: "Behavior",
                memberIDs: [runID, added.id],
                links: []
            )]
        )
    }

    /// A function with a formatting-only modification and a real one, and a function that is all formatting.
    static func noisyReport() -> RevisionFlowDeltaReport {
        let mixed = InteropFixture.entity("mixed", lines: 1 ... 5)
        let cosmetic = InteropFixture.entity("cosmetic", lines: 7 ... 9)
        return InteropFixture.report(
            [InteropFixture.change(old: mixed, new: mixed), InteropFixture.change(old: cosmetic, new: cosmetic)],
            functions: [
                InteropFixture.function(InteropFixture.change(old: mixed, new: mixed), nodes: [
                    InteropFixture.node("format", .modified, line: 2, noise: .formatting),
                    InteropFixture.node("real", .modified, line: 3),
                    InteropFixture.node("after", .affected, line: 4, triggers: ["format"])
                ]),
                InteropFixture.function(InteropFixture.change(old: cosmetic, new: cosmetic), nodes: [
                    InteropFixture.node("spaces", .modified, line: 8, noise: .formatting),
                    InteropFixture.node("tail", .retained, line: 9)
                ])
            ]
        )
    }

    /// An inlined local: a removed rewrite declaration whose outgoing edge goes with it. Every change is a rewrite,
    /// so the function is noise even though its edges changed: the added edge reroutes around the removed rewrite,
    /// which only the base graph shows.
    static func rewriteReport() -> RevisionFlowDeltaReport {
        let entity = InteropFixture.entity("inline", lines: 1 ... 4)
        let change = InteropFixture.change(old: entity, new: entity)
        let nodes = [
            InteropFixture.node("entry", .retained, line: nil, kind: .entry),
            InteropFixture.node("declare", .removed, line: 2, noise: .rewrite),
            InteropFixture.node("use", .modified, line: 3, noise: .rewrite)
        ]
        let edges = [
            InteropFixture.edge("entry", "declare", .removed),
            InteropFixture.edge("declare", "use", .removed),
            InteropFixture.edge("entry", "use", .added)
        ]
        func graph(_ side: String, _ node: (FlowNodeDelta) -> FlowNode?, _ edge: (FlowEdgeDelta) -> FlowEdge?)
            -> ControlFlowGraph
        {
            ControlFlowGraph(
                entityID: entity.id,
                nodes: nodes.compactMap(node),
                edges: edges.compactMap(edge),
                entryID: StableID(rawValue: "\(side).entry"),
                exitID: StableID(rawValue: "\(side).use"),
                errorExitID: StableID(rawValue: "\(side).use")
            )
        }
        let function = FunctionFlowDelta(
            id: StableID(rawValue: "function.inline"),
            entityChange: change,
            editScript: nil,
            oldGraph: graph("old", \.old, \.old),
            newGraph: graph("new", \.new, \.new),
            nodes: nodes,
            edges: edges
        )
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)
        return InteropFixture.report([change], functions: [function])
    }

    /// Two statements that swapped places: every node is retained and only fallthrough edges changed. The report
    /// has no concerns, so the gate decides `behavioral` from the edges.
    static func reorderedReport() -> RevisionFlowDeltaReport {
        let entity = InteropFixture.entity("swap", lines: 1 ... 4)
        let change = InteropFixture.change(old: entity, new: entity)
        let nodes = [
            InteropFixture.node("one", .retained, line: 3, oldLine: 2),
            InteropFixture.node("two", .retained, line: 2, oldLine: 3)
        ]
        let edges = [InteropFixture.edge("one", "two", .removed), InteropFixture.edge("two", "one", .added)]
        return InteropFixture.report([change], functions: [InteropFixture.function(change, nodes: nodes, edges: edges)])
    }

    /// A switch whose modified case edge enters case `a`, whose only change is formatting and whose label stays
    /// `case .a:`. The edge either moved there from case `b` (`movesEdge`, with a def-use edge that moved with it
    /// and changed its symbol) or changed its label from `case .b:`. Neither edge repeats a noisy endpoint's label
    /// on both sides, so the change is behavioral; with only the target side, each would look like a case edge that
    /// echoes its case's header.
    static func modifiedEdgeReport(movesEdge: Bool) -> RevisionFlowDeltaReport {
        let entity = InteropFixture.entity("dispatch", lines: 1 ... 6)
        let change = InteropFixture.change(old: entity, new: entity)
        let nodes = [
            InteropFixture.node("switch", .retained, line: 2, kind: .condition),
            InteropFixture.node(
                "a",
                .modified,
                line: 3,
                oldLine: 4,
                label: "case .a:",
                kind: .switchCase,
                noise: .formatting
            ),
            InteropFixture.node("b", .retained, line: 5, label: "case .b:", kind: .switchCase)
        ]
        func id(_ side: String, _ node: String) -> StableID {
            StableID(rawValue: "\(side).\(node)")
        }
        func edge(_ side: String, to target: String, label: String) -> FlowEdge {
            FlowEdge(source: id(side, "switch"), target: id(side, target), kind: .switchCase, label: label)
        }
        let edges = [FlowEdgeDelta(
            id: StableID(rawValue: "edge.switch.a"),
            old: movesEdge ? edge("old", to: "b", label: "case .a:") : edge("old", to: "a", label: "case .b:"),
            new: edge("new", to: "a", label: "case .a:"),
            state: .modified
        )]
        let function = InteropFixture.function(change, nodes: nodes, edges: edges)
        guard movesEdge else { return InteropFixture.report([change], functions: [function]) }
        let oldUse = DataFlowEdge(symbol: "v", definition: id("old", "switch"), use: id("old", "b"))
        let newUse = DataFlowEdge(symbol: "w", definition: id("new", "switch"), use: id("new", "a"))
        let withData = FunctionFlowDelta(
            id: function.id,
            entityChange: change,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: nodes,
            edges: edges,
            dataFlow: FunctionDataFlowDelta(
                oldGraph: nil,
                newGraph: nil,
                edges: [DataFlowEdgeDelta(id: newUse.id, old: oldUse, new: newUse, state: .modified)]
            ),
            classifications: []
        )
        return InteropFixture.report([change], functions: [withData])
    }

    private static func header(_ entity: SourceEntity, _ header: [String]) -> SourceEntity {
        SourceEntity(
            id: entity.id,
            kind: entity.kind,
            name: entity.name,
            qualifiedName: entity.qualifiedName,
            path: entity.path,
            range: entity.range,
            body: entity.body,
            parameterNames: ["x"],
            declarationHeader: header,
            containerPath: []
        )
    }
}
