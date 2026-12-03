import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class JSONSummaryTests: XCTestCase {
    private let exporter = FlowDeltaReportExporter()

    /// Pins the summary of the report the default goldens come from, and that the default JSON stays full.
    func testSummaryOfTheGoldenReportMatchesItsGoldenAndTheDefaultStaysFull() throws {
        let report = InteropFixture.goldenReport()
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "default-json-summary", withExtension: "txt", subdirectory: "Fixtures")
        )
        XCTAssertEqual(try exporter.jsonSummary(report), try String(contentsOf: url, encoding: .utf8))

        let full = try exporter.render(report, format: .json)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(full.utf8)) as? [String: Any])
        XCTAssertNil(object["detail"], "Full JSON keeps its 0.4 shape")
        XCTAssertNotNil(object["files"])
    }

    func testSummaryKeepsReviewFactsAndDropsRetainedNodesEdgesGraphsAndSyntax() throws {
        let json = try exporter.jsonSummary(detailedReport())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["detail"] as? String, "summary")
        XCTAssertEqual(
            object.keys.sorted(),
            ["base", "concerns", "detail", "diagnostics", "files", "schemaVersion", "target"]
        )
        for dropped in [
            "\"oldGraph\"",
            "\"newGraph\"",
            "\"body\"",
            "\"text\"",
            "\"unifiedDiff\"",
            "\"callGraph\"",
            "\"editScript\"",
            "\"syntaxIDs\"",
            "\"dataFlow\"",
            "\"retained\""
        ] {
            XCTAssertFalse(json.contains(dropped), dropped)
        }

        let summary = try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(json.utf8))
        let file = try XCTUnwrap(summary.files.first)
        XCTAssertEqual([file.oldPath, file.newPath], ["Sources/A.swift", "Sources/A.swift"])
        XCTAssertEqual(file.entityChanges.map(\.kind), [.modified, .added, .unchanged])
        XCTAssertEqual(file.entityChanges.first?.new?.declarationHeader, ["(", "x", ")"])
        let function = try XCTUnwrap(file.functions.first)
        XCTAssertEqual(function.name, "run()")
        XCTAssertEqual(function.counts, FlowDeltaJSONSummary.Counts(added: 1, removed: 1, modified: 1, affected: 1))
        XCTAssertEqual(function.classifications, [.conditionChanged])
        XCTAssertNil(function.noise)
        XCTAssertEqual(function.nodes.map(\.id.rawValue), ["added", "affected", "modified", "removed"])
        let modified = try XCTUnwrap(function.nodes.first { $0.id.rawValue == "modified" })
        XCTAssertEqual(modified.label, "if y")
        XCTAssertEqual(modified.oldLabel, "if x")
        XCTAssertEqual(modified.oldRanges, [InteropFixture.range(3)])
        XCTAssertEqual(modified.newRanges, [InteropFixture.range(3)])
        XCTAssertEqual(modified.noise, nil)
        let added = try XCTUnwrap(function.nodes.first { $0.id.rawValue == "added" })
        XCTAssertNil(added.oldRanges)
        XCTAssertNil(added.oldLabel)
        let affected = try XCTUnwrap(function.nodes.first { $0.id.rawValue == "affected" })
        XCTAssertEqual(affected.causality.map(\.triggerID.rawValue), ["modified"])
        XCTAssertEqual(Set(function.edges.map(\.id.rawValue)), ["edge.entry.removed", "edge.modified.added"])
        let addedEdge = try XCTUnwrap(function.edges.first { $0.id.rawValue == "edge.modified.added" })
        XCTAssertEqual([addedEdge.source.rawValue, addedEdge.target.rawValue], ["modified", "added"])
        XCTAssertEqual(Set(function.dataEdges.map(\.symbol)), ["x", "y"])
        let changedUse = try XCTUnwrap(function.dataEdges.first { $0.symbol == "y" })
        XCTAssertEqual([changedUse.definition.rawValue, changedUse.use.rawValue], ["modified", "affected"])
        let entry = try XCTUnwrap(function.endpoints.first)
        XCTAssertEqual(function.endpoints.map(\.id.rawValue), ["entry"], "Both edges from entry need one stub")
        XCTAssertEqual(entry.kind, .entry)
        XCTAssertEqual(entry.label, "entry")
        XCTAssertEqual(entry.oldRanges, [])
        XCTAssertEqual(entry.newRanges, [])
        XCTAssertEqual(summary.concerns?.map(\.title), ["Behavior"])
        XCTAssertEqual(summary.diagnostics.map(\.message), ["Partial parse."])
        XCTAssertEqual(file.diagnostics.map(\.message), ["File note."])
    }

    func testSummaryRoundTripsThroughItsOwnDecoder() throws {
        let json = try exporter.jsonSummary(detailedReport())
        let summary = try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(json.utf8))
        XCTAssertEqual(summary, FlowDeltaJSONSummary(report: detailedReport()))
        XCTAssertEqual(summary.schemaVersion, FlowDeltaJSONDocument.currentSchemaVersion)
        XCTAssertEqual(summary.detail, .summary)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(try String(bytes: encoder.encode(summary), encoding: .utf8).map { $0 + "\n" }, json)
    }

    func testEachDocumentRefusesTheOtherDetail() throws {
        let summary = try exporter.jsonSummary(detailedReport())
        XCTAssertThrowsError(try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(summary.utf8))) {
            XCTAssertEqual($0 as? FlowDeltaJSONDetailError, .summary)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: Data(summary.utf8)))

        for full in try [
            exporter.render(detailedReport(), format: .json),
            exporter.render(detailedReport(), format: .json, options: FlowDeltaExportOptions(includeWalkthrough: true))
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(full.utf8))) {
                XCTAssertEqual($0 as? FlowDeltaJSONDetailError, .notSummary)
            }
        }
        XCTAssertEqual(
            FlowDeltaJSONDetailError.summary.description,
            "The JSON is a summary (\"detail\": \"summary\"), which has no flow graphs, syntax or sources."
        )
    }

    func testSummaryFromANewerSchemaOrWithoutAFileSideIsRejected() throws {
        let json = try exporter.jsonSummary(detailedReport())
        let newer = json.replacingOccurrences(of: "\"schemaVersion\" : 1", with: "\"schemaVersion\" : 2")
        XCTAssertNotEqual(newer, json)
        XCTAssertThrowsError(try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(newer.utf8))) { error in
            guard case let DecodingError.dataCorrupted(context) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(
                context.debugDescription,
                "The JSON declares schemaVersion 2, but this FlowDelta reads up to schemaVersion 1."
            )
        }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        var files = try XCTUnwrap(object["files"] as? [[String: Any]])
        files[0]["oldPath"] = nil
        files[0]["newPath"] = nil
        object["files"] = files
        let sideless = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: sideless)) {
            guard case DecodingError.dataCorrupted = $0 else { return XCTFail("\($0)") }
        }
    }

    func testSummaryAppliesTheNoisePolicyAndCarriesTheWalkthroughAndAppendices() throws {
        let report = noisyReport()
        let shown = try summary(of: report)
        XCTAssertEqual(mixed(shown)?.nodes.map(\.id.rawValue), ["after", "format", "real"])
        XCTAssertNil(shown.walkthrough)
        XCTAssertNil(shown.appendices)

        let options = FlowDeltaExportOptions(noise: .hideFormatting, includeWalkthrough: true)
        let hidden = try summary(of: report, options: options, appendices: [NoteAppendix(key: "note")])
        XCTAssertEqual(mixed(hidden)?.nodes.map(\.id.rawValue), ["real"])
        XCTAssertEqual(
            mixed(hidden)?.counts,
            FlowDeltaJSONSummary.Counts(added: 0, removed: 0, modified: 1, affected: 0)
        )
        XCTAssertEqual(hidden.files.first?.functions.map(\.name), ["cosmetic()", "mixed()"])
        XCTAssertEqual(hidden.files.first?.functions.first?.nodes, [], "An all-formatting function keeps no nodes")
        XCTAssertEqual(hidden.walkthrough?.count, 1)
        XCTAssertEqual(hidden.appendices?["note"], .object(["text": .string("hello")]))

        XCTAssertThrowsError(try exporter.jsonSummary(
            report,
            appendices: [NoteAppendix(key: "note"), NoteAppendix(key: "note")]
        )) {
            XCTAssertEqual($0 as? FlowDeltaExportAppendixError, .duplicateKey("note"))
        }
        XCTAssertThrowsError(try exporter.jsonSummary(report, appendices: [NoteAppendix(key: "")])) {
            XCTAssertEqual($0 as? FlowDeltaExportAppendixError, .emptyKey)
        }
    }

    /// The report a summary reads back as renders the same table, under every triage option, and trips the same
    /// gates as the full report it summarizes.
    func testTheReportOfASummaryRendersTheSameTableAndTripsTheSameGates() throws {
        let tableOptions = [
            FlowDeltaExportOptions.default,
            FlowDeltaExportOptions(groupByConcern: true),
            FlowDeltaExportOptions(listsUnchangedEntities: false, maximumWidth: 60)
        ]
        for (name, report) in [
            ("detailed", detailedReport()),
            ("noisy", noisyReport()),
            ("rewrite", rewriteReport()),
            ("reordered", reorderedReport()),
            ("golden", InteropFixture.goldenReport())
        ] {
            let read = try summary(of: report).report
            for options in tableOptions {
                XCTAssertEqual(
                    try exporter.render(read, format: .table, options: options),
                    try exporter.render(report, format: .table, options: options),
                    name
                )
            }
            for condition in FlowDeltaGate.Condition.allCases {
                let gate = FlowDeltaGate(conditions: [condition])
                XCTAssertEqual(
                    gate.evaluate(read, noise: .showAll),
                    gate.evaluate(report, noise: .showAll),
                    "\(name) \(condition)"
                )
            }
        }
        XCTAssertEqual(
            FlowDeltaGate(conditions: Set(FlowDeltaGate.Condition.allCases)).evaluate(rewriteReport(), noise: .showAll),
            [.modified, .any],
            "A rewrite with a tolerated edge is a modification but not behavioral"
        )
        XCTAssertEqual(
            FlowDeltaGate(conditions: [.behavioral]).evaluate(reorderedReport(), noise: .showAll),
            [.behavioral],
            "Reordered statements change only edges"
        )
    }

    /// Every control and def-use edge a summary keeps ends at a node it keeps, or at the stub of a retained node in
    /// `endpoints`; and every stub is such an end.
    func testNoKeptEdgeDangles() throws {
        let policies: [FlowNoisePolicy] = [.showAll, .hideCosmetic]
        for (name, report) in [
            ("detailed", detailedReport()),
            ("noisy", noisyReport()),
            ("rewrite", rewriteReport()),
            ("reordered", reorderedReport()),
            ("golden", InteropFixture.goldenReport())
        ] {
            for noise in policies {
                let options = FlowDeltaExportOptions(noise: noise)
                for function in try summary(of: report, options: options).files.flatMap(\.functions) {
                    let label = "\(name) \(noise) \(function.name)"
                    let kept = Set(function.nodes.map(\.id))
                    let stubs = function.endpoints.map(\.id)
                    XCTAssertEqual(stubs, stubs.sorted { $0.rawValue < $1.rawValue }, label)
                    XCTAssertEqual(Set(stubs).count, stubs.count, label)
                    XCTAssertTrue(kept.isDisjoint(with: stubs), label)
                    let ends = function.edges.flatMap { [$0.source, $0.target] }
                        + function.dataEdges.flatMap { [$0.definition, $0.use] }
                    XCTAssertTrue(Set(ends).isSubset(of: kept.union(stubs)), label)
                    XCTAssertEqual(Set(stubs), Set(ends).subtracting(kept), label)
                }
            }
        }
    }

    func testTheReportOfASummaryKeepsOnlyChangedNodesAndHasNoGraphsOrSources() throws {
        let read = try summary(of: detailedReport()).report
        XCTAssertEqual(read.base, RevisionIdentity("base"))
        XCTAssertEqual(read.files.map(\.path), ["Sources/A.swift"])
        XCTAssertEqual(read.files.first?.comparison.new?.text, "")
        XCTAssertNil(read.callGraph)
        let function = try XCTUnwrap(read.functionDeltas.first)
        XCTAssertNil(function.oldGraph)
        XCTAssertNil(function.newGraph)
        XCTAssertNil(function.editScript)
        XCTAssertEqual(function.nodes.map(\.id.rawValue), ["added", "affected", "modified", "removed"])
        XCTAssertEqual(function.nodes.first { $0.id.rawValue == "modified" }?.old?.label, "if x")
        XCTAssertEqual(Set(function.edges.map(\.state)), [.added, .removed])
        XCTAssertEqual(Set(function.dataFlow?.edges.map(\.state) ?? []), [.added, .modified])
        XCTAssertEqual(read.entityChanges.map(\.kind), [.modified, .added, .unchanged])
        XCTAssertEqual(read.entityChanges.first?.new?.body.children, [])
    }

    // MARK: - Fixtures

    private func mixed(_ summary: FlowDeltaJSONSummary) -> FlowDeltaJSONSummary.Function? {
        summary.files.first?.functions.first { $0.name == "mixed()" }
    }

    private func summary(
        of report: RevisionFlowDeltaReport,
        options: FlowDeltaExportOptions = .default,
        appendices: [any FlowDeltaExportAppendix] = []
    ) throws -> FlowDeltaJSONSummary {
        let json = try exporter.jsonSummary(report, options: options, appendices: appendices)
        return try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(json.utf8))
    }

    /// The modified `run()`, whose header gained a parameter.
    private func runChange() -> EntityChange {
        EntityChange(
            kind: .modified,
            old: header(InteropFixture.entity("run", lines: 1 ... 9), ["(", ")"]),
            new: header(InteropFixture.entity("run", lines: 1 ... 9), ["(", "x", ")"]),
            confidence: MatchConfidence(tier: .signature, score: 0.9)
        )
    }

    /// `run()`'s delta: every node state, retained and changed edges, changed data edges and graphs. The removed
    /// edge and the added data edge leave the retained entry node.
    private func runFunction() -> FunctionFlowDelta {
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
    private func detailedReport() -> RevisionFlowDeltaReport {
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
    private func noisyReport() -> RevisionFlowDeltaReport {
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
    private func rewriteReport() -> RevisionFlowDeltaReport {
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
    private func reorderedReport() -> RevisionFlowDeltaReport {
        let entity = InteropFixture.entity("swap", lines: 1 ... 4)
        let change = InteropFixture.change(old: entity, new: entity)
        let nodes = [
            InteropFixture.node("one", .retained, line: 3, oldLine: 2),
            InteropFixture.node("two", .retained, line: 2, oldLine: 3)
        ]
        let edges = [InteropFixture.edge("one", "two", .removed), InteropFixture.edge("two", "one", .added)]
        return InteropFixture.report([change], functions: [InteropFixture.function(change, nodes: nodes, edges: edges)])
    }

    private func header(_ entity: SourceEntity, _ header: [String]) -> SourceEntity {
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

/// An appendix with one line of text.
private struct NoteAppendix: FlowDeltaExportAppendix, Encodable {
    let key: String
    var title: String {
        "Note"
    }

    let note = "hello"

    func text() -> String {
        note
    }

    func markdown() -> String {
        note
    }

    private enum CodingKeys: String, CodingKey {
        case note = "text"
    }
}
