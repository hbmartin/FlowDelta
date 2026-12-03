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
        let json = try exporter.jsonSummary(SummaryFixture.detailedReport())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["detail"] as? String, "summary")
        XCTAssertEqual(
            object.keys.sorted(),
            ["base", "concerns", "detail", "diagnostics", "files", "noisePolicy", "schemaVersion", "target"]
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
        let json = try exporter.jsonSummary(SummaryFixture.detailedReport())
        let summary = try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(json.utf8))
        XCTAssertEqual(summary, FlowDeltaJSONSummary(report: SummaryFixture.detailedReport(), noisePolicy: .showAll))
        XCTAssertEqual(summary.schemaVersion, FlowDeltaJSONDocument.currentSchemaVersion)
        XCTAssertEqual(summary.detail, .summary)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(try String(bytes: encoder.encode(summary), encoding: .utf8).map { $0 + "\n" }, json)
    }

    func testEachDocumentRefusesTheOtherDetail() throws {
        let summary = try exporter.jsonSummary(SummaryFixture.detailedReport())
        XCTAssertThrowsError(try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(summary.utf8))) {
            XCTAssertEqual($0 as? FlowDeltaJSONDetailError, .summary)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: Data(summary.utf8)))

        for full in try [
            exporter.render(SummaryFixture.detailedReport(), format: .json),
            exporter.render(
                SummaryFixture.detailedReport(),
                format: .json,
                options: FlowDeltaExportOptions(includeWalkthrough: true)
            )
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
        let json = try exporter.jsonSummary(SummaryFixture.detailedReport())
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
        let report = SummaryFixture.noisyReport()
        let shown = try summary(of: report)
        XCTAssertEqual(mixed(shown)?.nodes.map(\.id.rawValue), ["after", "format", "real"])
        XCTAssertEqual(shown.noisePolicy, .showAll)
        XCTAssertNil(FlowDeltaJSONSummary(report: report).noisePolicy, "A summary made directly does not know it")
        XCTAssertEqual(FlowDeltaJSONSummary(report: report, noisePolicy: .hideCosmetic).noisePolicy, .hideCosmetic)
        XCTAssertNil(shown.walkthrough)
        XCTAssertNil(shown.appendices)

        let options = FlowDeltaExportOptions(noise: .hideFormatting, includeWalkthrough: true)
        let hidden = try summary(of: report, options: options, appendices: [NoteAppendix(key: "note")])
        XCTAssertEqual(mixed(hidden)?.nodes.map(\.id.rawValue), ["real"])
        XCTAssertEqual(hidden.noisePolicy, .hideFormatting)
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
        for (name, report) in SummaryFixture.all() {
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
            FlowDeltaGate(conditions: Set(FlowDeltaGate.Condition.allCases)).evaluate(
                SummaryFixture.rewriteReport(),
                noise: .showAll
            ),
            [.modified, .any],
            "A rewrite with a tolerated edge is a modification but not behavioral"
        )
        XCTAssertEqual(
            FlowDeltaGate(conditions: [.behavioral]).evaluate(SummaryFixture.reorderedReport(), noise: .showAll),
            [.behavioral],
            "Reordered statements change only edges"
        )
        for movesEdge in [true, false] {
            XCTAssertEqual(
                FlowDeltaGate(conditions: [.behavioral]).evaluate(
                    SummaryFixture.modifiedEdgeReport(movesEdge: movesEdge),
                    noise: .showAll
                ),
                [.behavioral],
                "A case edge that does not echo its noisy case on both sides is behavioral"
            )
        }
    }

    /// A modified control edge keeps its base edge's ends and label, and a modified def-use edge its base ends and
    /// symbol, so the report a summary reads back has both sides. Added and removed edges have one side.
    func testAModifiedEdgeKeepsBothSides() throws {
        let moved = try onlyFunction(of: SummaryFixture.modifiedEdgeReport(movesEdge: true))
        let edge = try XCTUnwrap(moved.edges.first)
        XCTAssertEqual([edge.source, edge.target].map(\.rawValue), ["switch", "a"])
        XCTAssertEqual([edge.oldSource, edge.oldTarget].map(\.?.rawValue), ["switch", "b"])
        XCTAssertEqual([edge.label, edge.oldLabel], ["case .a:", "case .a:"])
        let dataEdge = try XCTUnwrap(moved.dataEdges.first)
        XCTAssertEqual([dataEdge.symbol, dataEdge.definition.rawValue, dataEdge.use.rawValue], ["w", "switch", "a"])
        XCTAssertEqual(
            [dataEdge.oldSymbol, dataEdge.oldDefinition?.rawValue, dataEdge.oldUse?.rawValue],
            ["v", "switch", "b"]
        )
        XCTAssertEqual(moved.endpoints.map(\.id.rawValue), ["b", "switch"], "A base end is a stub too")

        let relabeled = try onlyFunction(of: SummaryFixture.modifiedEdgeReport(movesEdge: false))
        XCTAssertEqual(relabeled.edges.first?.oldTarget?.rawValue, "a")
        XCTAssertEqual(relabeled.edges.first?.oldLabel, "case .b:")

        let readBack = try summary(of: SummaryFixture.modifiedEdgeReport(movesEdge: true)).report
        let read = try XCTUnwrap(readBack.functionDeltas.first)
        let readEdge = try XCTUnwrap(read.edges.first)
        XCTAssertEqual([readEdge.old?.target.rawValue, readEdge.new?.target.rawValue], ["b", "a"])
        let readDataEdge = try XCTUnwrap(read.dataFlow?.edges.first)
        XCTAssertEqual([readDataEdge.old?.symbol, readDataEdge.new?.symbol], ["v", "w"])
        XCTAssertEqual([readDataEdge.old?.use.rawValue, readDataEdge.new?.use.rawValue], ["b", "a"])

        let run = try onlyFunction(of: SummaryFixture.detailedReport())
        for edge in run.edges {
            XCTAssertEqual([edge.oldSource, edge.oldTarget], [nil, nil], edge.id.rawValue)
            XCTAssertNil(edge.oldLabel, edge.id.rawValue)
        }
        let oldSides = Dictionary(uniqueKeysWithValues: run.dataEdges.map {
            ($0.symbol, [$0.oldSymbol, $0.oldDefinition?.rawValue, $0.oldUse?.rawValue])
        })
        XCTAssertEqual(oldSides, ["x": [nil, nil, nil], "y": ["y", "modified", "affected"]])
    }

    /// Every control and def-use edge a summary keeps ends at a node it keeps, or at the stub of a retained node in
    /// `endpoints`; and every stub is such an end.
    func testNoKeptEdgeDangles() throws {
        let policies: [FlowNoisePolicy] = [.showAll, .hideCosmetic]
        for (name, report) in SummaryFixture.all() {
            for noise in policies {
                let options = FlowDeltaExportOptions(noise: noise)
                for function in try summary(of: report, options: options).files.flatMap(\.functions) {
                    let label = "\(name) \(noise) \(function.name)"
                    let kept = Set(function.nodes.map(\.id))
                    let stubs = function.endpoints.map(\.id)
                    XCTAssertEqual(stubs, stubs.sorted { $0.rawValue < $1.rawValue }, label)
                    XCTAssertEqual(Set(stubs).count, stubs.count, label)
                    XCTAssertTrue(kept.isDisjoint(with: stubs), label)
                    let ends = Set((
                        function.edges.flatMap { [$0.source, $0.target, $0.oldSource, $0.oldTarget] }
                            + function.dataEdges.flatMap { [$0.definition, $0.use, $0.oldDefinition, $0.oldUse] }
                    ).compactMap(\.self))
                    XCTAssertTrue(ends.isSubset(of: kept.union(stubs)), label)
                    XCTAssertEqual(Set(stubs), ends.subtracting(kept), label)
                }
            }
        }
    }

    func testTheReportOfASummaryKeepsOnlyChangedNodesAndHasNoGraphsOrSources() throws {
        let read = try summary(of: SummaryFixture.detailedReport()).report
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

    /// The first function of the summary of `report`.
    private func onlyFunction(of report: RevisionFlowDeltaReport) throws -> FlowDeltaJSONSummary.Function {
        try XCTUnwrap(summary(of: report).files.first?.functions.first)
    }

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
