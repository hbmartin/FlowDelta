import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class ExportOptionsTests: XCTestCase {
    private let exporter = FlowDeltaReportExporter()

    func testLegacyMethodReferenceAndWalkthroughJSONRemainCompatible() throws {
        let render: (RevisionFlowDeltaReport, FlowDeltaExportFormat) throws -> String = exporter.render
        let report = makeReport(concerns: nil)
        let expected = try exporter.render(report, format: .table, options: .default)
        XCTAssertEqual(try render(report, .table), expected)
        let json = """
        {
            "id":"legacy","functionID":"old","functionName":"f()",
            "nodeIDs":[],"affectedNodeIDs":[],"narration":"Adds a step"
        }
        """
        let step = try JSONDecoder().decode(FlowWalkthroughStep.self, from: Data(json.utf8))
        XCTAssertNil(step.entityID)
        XCTAssertNil(step.kind)
        XCTAssertNil(step.edgeIDs)
    }

    func testWalkthroughFollowsTriageInBothGroupingModes() throws {
        let original = makeReport(concerns: nil)
        let file = try XCTUnwrap(original.files.first)
        let alpha = try XCTUnwrap(file.functionDeltas.first)
        let betaChange = try XCTUnwrap(file.entityChanges.first { $0.new?.name == "beta" })
        let beta = FunctionFlowDelta(
            id: StableID(rawValue: "f.beta"),
            entityChange: betaChange,
            editScript: nil,
            oldGraph: alpha.oldGraph,
            newGraph: alpha.newGraph,
            nodes: alpha.nodes,
            edges: []
        )
        let report = RevisionFlowDeltaReport(
            base: original.base,
            target: original.target,
            files: [FileFlowDelta(
                comparison: file.comparison,
                entityChanges: [betaChange, alpha.entityChange],
                functionDeltas: [alpha, beta]
            )],
            concerns: [FlowConcern(
                id: StableID(rawValue: "concern.alpha"),
                kind: .behavioral,
                title: "alpha",
                memberIDs: [entityID("alpha")],
                links: []
            )]
        )
        for grouped in [false, true] {
            let json = try exporter.render(
                report,
                format: .json,
                options: FlowDeltaExportOptions(groupByConcern: grouped, includeWalkthrough: true)
            )
            let document = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(json.utf8))
            let expected = grouped ? ["alpha()", "beta()"] : ["beta()", "alpha()"]
            XCTAssertEqual(document.walkthrough.map(\.functionName), expected)
        }
    }

    func testNoiseOptionHidesCosmeticNodesAndSaysHowMany() throws {
        let report = makeReport(concerns: nil)
        let shown = try exporter.render(report, format: .table)
        XCTAssertTrue(shown.contains("• alpha(): 0 added, 0 removed, 1 modified, 1 affected"), shown)
        XCTAssertFalse(shown.contains("Noise:"))

        let hidden = try exporter.render(report, format: .table, options: FlowDeltaExportOptions(noise: .hideCosmetic))
        XCTAssertFalse(hidden.contains("• alpha():"), "A function left without changes has no line")
        XCTAssertTrue(hidden.contains("Noise: 1 node change hidden (hide-cosmetic)."), hidden)
        let markdown = try exporter.render(
            report,
            format: .markdown,
            options: FlowDeltaExportOptions(noise: .hideCosmetic)
        )
        XCTAssertTrue(markdown.contains("> Noise: 1 node change hidden (hide-cosmetic)."), markdown)
        let mermaid = try exporter.render(
            report,
            format: .mermaid,
            options: FlowDeltaExportOptions(noise: .hideCosmetic)
        )
        XCTAssertFalse(mermaid.contains(":::modified"))
        XCTAssertFalse(mermaid.contains(":::affected"))
    }

    func testGroupingOrdersTriageByConcernAndNotesATangledRevision() throws {
        let concerns = [
            FlowConcern(
                id: StableID(rawValue: "c.beta"),
                kind: .behavioral,
                title: "`beta`",
                memberIDs: [entityID("beta")],
                links: []
            ),
            FlowConcern(
                id: StableID(rawValue: "c.alpha"),
                kind: .behavioral,
                title: "`alpha`",
                memberIDs: [entityID("alpha")],
                links: []
            )
        ]
        let report = makeReport(concerns: concerns)
        let options = FlowDeltaExportOptions(groupByConcern: true)

        let table = try exporter.render(report, format: .table, options: options)
        let order = [
            "▸ `beta` — behavioral",
            "MODIFIED   beta()",
            "▸ `alpha` — behavioral",
            "MODIFIED   alpha()",
            "▸ Unchanged",
            "UNCHANGED"
        ]
        let positions = try order.map { try XCTUnwrap(table.range(of: $0)?.lowerBound, $0) }
        XCTAssertEqual(positions, positions.sorted(), table)
        XCTAssertTrue(table.contains("Tangled revision: 2 separate behavioral concerns."))

        let markdown = try exporter.render(report, format: .markdown, options: options)
        XCTAssertTrue(markdown.contains("### `beta` — behavioral\n\n| Change |"), markdown)
        XCTAssertTrue(markdown.contains("\n\n### Unchanged\n"), markdown)
        XCTAssertTrue(markdown.contains("> Tangled revision: 2 separate behavioral concerns."))

        let ungrouped = makeReport(concerns: nil)
        XCTAssertEqual(
            try exporter.render(ungrouped, format: .table, options: options),
            try exporter.render(ungrouped, format: .table)
        )
    }

    func testWalkthroughIsAppendedToTableMarkdownAndJSONButNotMermaid() throws {
        let report = makeReport(concerns: nil)
        let options = FlowDeltaExportOptions(includeWalkthrough: true)
        let narration = "Changes `total = a` to `total = a // sum` — affects 1 node by control."

        let table = try exporter.render(report, format: .table, options: options)
        XCTAssertTrue(table.hasSuffix("Walkthrough:\n  1. alpha(): \(narration)\n"), table)
        let markdown = try exporter.render(report, format: .markdown, options: options)
        XCTAssertTrue(markdown.contains("## Walkthrough\n\n1. **`alpha()`** — \(narration)\n"), markdown)
        let json = try exporter.render(report, format: .json, options: options)
        let document = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.report, report)
        XCTAssertEqual(document.walkthrough.map(\.narration), [narration])
        XCTAssertEqual(
            try exporter.render(report, format: .mermaid, options: options),
            try exporter.render(report, format: .mermaid)
        )

        let quiet = try exporter.render(
            report,
            format: .table,
            options: FlowDeltaExportOptions(noise: .hideCosmetic, includeWalkthrough: true)
        )
        XCTAssertTrue(quiet.hasSuffix("Walkthrough:\n"), "Hidden noise leaves no steps")
        XCTAssertEqual(FlowDeltaExportOptions.default, FlowDeltaExportOptions())
    }

    func testDefaultOptionsSpellOutEveryFieldAndKeepTheLegacyInitializer() {
        let legacy: (FlowNoisePolicy, Bool, Bool) -> FlowDeltaExportOptions =
            FlowDeltaExportOptions.init(noise:groupByConcern:includeWalkthrough:)
        let full = FlowDeltaExportOptions(
            noise: .showAll,
            groupByConcern: false,
            includeWalkthrough: false,
            listsUnchangedEntities: true,
            maximumWidth: nil,
            style: .plain
        )
        XCTAssertEqual(FlowDeltaExportOptions.default, full)
        XCTAssertEqual(legacy(.showAll, false, false), full)
        XCTAssertEqual(FlowDeltaExportOptions(maximumWidth: 80).maximumWidth, 80)
    }

    func testHidingUnchangedEntitiesOmitsTheirRowsButKeepsTheSummary() throws {
        let report = makeReport(concerns: nil)
        let hidden = FlowDeltaExportOptions(listsUnchangedEntities: false)
        let shown = try exporter.render(report, format: .table)
        let table = try exporter.render(report, format: .table, options: hidden)
        XCTAssertTrue(shown.contains("UNCHANGED  gamma()"), shown)
        XCTAssertFalse(table.contains("gamma()"), table)
        XCTAssertTrue(table.contains("MODIFIED  alpha()"), "Widths come from the rows shown")
        XCTAssertEqual(summaryLine(table), summaryLine(shown))
        XCTAssertEqual(
            summaryLine(table),
            "Summary: 1 source file(s), 0 added, 0 removed, 2 modified, 0 moved, 0 renamed."
        )

        let markdown = try exporter.render(report, format: .markdown, options: hidden)
        XCTAssertFalse(markdown.contains("gamma()"), markdown)
        XCTAssertTrue(markdown.contains("| modified | `alpha()` |"), markdown)
        XCTAssertEqual(summaryLine(markdown), summaryLine(shown))
        for format in [FlowDeltaExportFormat.json, .mermaid] {
            let rendered = try exporter.render(report, format: format, options: hidden)
            XCTAssertEqual(rendered, try exporter.render(report, format: format), format.rawValue)
        }

        let concerns = [FlowConcern(
            id: StableID(rawValue: "c.alpha"),
            kind: .behavioral,
            title: "alpha",
            memberIDs: [entityID("alpha"), entityID("beta")],
            links: []
        )]
        var grouped = hidden
        grouped.groupByConcern = true
        let groupedTable = try exporter.render(makeReport(concerns: concerns), format: .table, options: grouped)
        XCTAssertTrue(groupedTable.contains("▸ alpha — behavioral"), groupedTable)
        XCTAssertFalse(groupedTable.contains("Unchanged"), "An emptied section loses its heading")
        let groupedMarkdown = try exporter.render(makeReport(concerns: concerns), format: .markdown, options: grouped)
        XCTAssertTrue(groupedMarkdown.contains("### alpha — behavioral"), groupedMarkdown)
        XCTAssertFalse(groupedMarkdown.contains("Unchanged"), groupedMarkdown)

        let onlyUnchanged = try exporter.render(
            ExportFixture.report([ExportFixture.change(.unchanged, "gamma")]),
            format: .markdown,
            options: hidden
        )
        XCTAssertTrue(
            onlyUnchanged.contains("| Change | Entity | Path | Confidence |\n| --- | --- | --- | --- |\n\n"),
            "The ungrouped list keeps its header, as for a report without entities"
        )
    }

    func testMaximumWidthAndStyleShapeOnlyTheTable() throws {
        let report = makeReport(concerns: nil, path: "Sources/Very/Long/Directory/Structure/A.swift")
        let options = FlowDeltaExportOptions(maximumWidth: 50, style: .ansi)
        let table = try exporter.render(report, format: .table, options: options)
        let lines = table.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines[0], "CHANGE     ENTITY   PATH                CONFIDENCE")
        XCTAssertEqual(lines[2], "\u{1B}[33mMODIFIED\u{1B}[0m   alpha()  Sources/Very/Long…  —         ")
        XCTAssertEqual(lines[4], "\u{1B}[2mUNCHANGED\u{1B}[0m  gamma()  Sources/Very/Long…  —         ")
        let widths = lines[0 ... 4].map { DisplayWidth.columns(of: ExportFixture.strippingANSI($0)) }
        XCTAssertEqual(widths, [50, 50, 50, 50, 50])
        XCTAssertFalse(lines[5...].joined().contains("\u{1B}"), "Only CHANGE cells are colored")
        XCTAssertTrue(table.contains("• alpha(): 0 added"), "Lines outside the table are not truncated")

        for format in [FlowDeltaExportFormat.json, .mermaid, .markdown] {
            XCTAssertEqual(
                try exporter.render(report, format: format, options: options),
                try exporter.render(report, format: format),
                format.rawValue
            )
        }
    }

    func testNonPositiveMaximumWidthMeansNoLimit() throws {
        XCTAssertNil(FlowDeltaExportOptions(maximumWidth: 0).maximumWidth)
        XCTAssertEqual(FlowDeltaExportOptions(maximumWidth: -4), .default)
        var options = FlowDeltaExportOptions(maximumWidth: 40)
        options.maximumWidth = 0
        XCTAssertEqual(options, .default)

        let report = makeReport(concerns: nil, path: "Sources/Very/Long/Directory/Structure/A.swift")
        let zero = try exporter.render(report, format: .table, options: FlowDeltaExportOptions(maximumWidth: 0))
        XCTAssertEqual(zero, try exporter.render(report, format: .table))
    }

    func testTableFormatEscapesControlCharactersInEveryLine() throws {
        let name = "evil\u{1B}[2J\u{1B}]0;title\u{7}()"
        let escaped = #"evil\u{1B}[2J\u{1B}]0;title\u{7}()"#
        let change = ExportFixture.change(.modified, "evil", qualifiedName: name)
        let function = ExportFixture.function(change, nodes: [ExportFixture.node("statement", .modified)])
        let report = ExportFixture.report([change], functions: [function])
        let plain = try exporter.render(
            report,
            format: .table,
            options: FlowDeltaExportOptions(includeWalkthrough: true)
        )

        XCTAssertFalse(plain.contains("\u{1B}"), plain)
        XCTAssertFalse(plain.contains("\u{7}"), plain)
        XCTAssertTrue(plain.contains("MODIFIED  \(escaped)"), plain)
        XCTAssertTrue(plain.contains("• \(escaped): 0 added"), plain)
        XCTAssertTrue(plain.contains("  1. \(escaped): "), plain)

        let ansi = try exporter.render(
            report,
            format: .table,
            options: FlowDeltaExportOptions(includeWalkthrough: true, style: .ansi)
        )
        XCTAssertEqual(ExportFixture.strippingANSI(ansi), plain, "Only the style's own escapes reach the terminal")
    }

    // MARK: Fixture

    private func summaryLine(_ output: String) -> String? {
        output.split(separator: "\n").first { $0.hasPrefix("Summary:") }.map(String.init)
    }

    private func entityID(_ name: String) -> StableID {
        StableID(rawValue: "entity.\(name)")
    }

    /// `alpha` changes a comment inside a statement that controls one node; `beta` changes nothing in its body;
    /// `gamma` is unchanged.
    private func makeReport(concerns: [FlowConcern]?, path: String = "A.swift") -> RevisionFlowDeltaReport {
        let location = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        let range = SourceRange(start: location, end: location)
        func entity(_ name: String) -> SourceEntity {
            SourceEntity(
                id: entityID(name),
                kind: .function,
                name: name,
                qualifiedName: "\(name)()",
                path: path,
                range: range,
                body: SyntaxNode(id: StableID(rawValue: "body.\(name)"), kind: "statements", range: range, text: "")
            )
        }
        let alpha = EntityChange(kind: .modified, old: entity("alpha"), new: entity("alpha"), confidence: nil)
        let beta = EntityChange(kind: .modified, old: entity("beta"), new: entity("beta"), confidence: nil)
        let gamma = EntityChange(kind: .unchanged, old: entity("gamma"), new: entity("gamma"), confidence: nil)

        let entry = FlowNode(id: StableID(rawValue: "entry"), kind: .entry, label: "Entry", sourceOrder: 0)
        let old = FlowNode(id: StableID(rawValue: "old.total"), kind: .basicBlock, label: "total = a", sourceOrder: 1)
        let new = FlowNode(
            id: StableID(rawValue: "new.total"),
            kind: .basicBlock,
            label: "total = a // sum",
            sourceOrder: 1
        )
        let use = FlowNode(id: StableID(rawValue: "use"), kind: .basicBlock, label: "return total", sourceOrder: 2)
        func graph(_ statement: FlowNode) -> ControlFlowGraph {
            ControlFlowGraph(
                entityID: entityID("alpha"),
                nodes: [entry, statement, use],
                edges: [
                    FlowEdge(source: entry.id, target: statement.id, kind: .fallthrough),
                    FlowEdge(source: statement.id, target: use.id, kind: .fallthrough)
                ],
                entryID: entry.id,
                exitID: use.id,
                errorExitID: use.id
            )
        }
        let changed = FlowNodeDelta(
            id: StableID(rawValue: "d.total"),
            old: old,
            new: new,
            state: .modified,
            noise: .formatting
        )
        let nodes = [
            FlowNodeDelta(id: StableID(rawValue: "d.entry"), old: entry, new: entry, state: .retained),
            changed,
            FlowNodeDelta(id: StableID(rawValue: "d.use"), old: use, new: use, state: .affected, causality: [
                CausalityLink(
                    triggerID: changed.id,
                    affectedID: StableID(rawValue: "d.use"),
                    basis: .control,
                    explanation: ""
                )
            ])
        ]
        let alphaDelta = FunctionFlowDelta(
            id: StableID(rawValue: "f.alpha"),
            entityChange: alpha,
            editScript: nil,
            oldGraph: graph(old),
            newGraph: graph(new),
            nodes: nodes,
            edges: []
        )
        let snapshot = SourceSnapshot(path: "A.swift", revision: RevisionIdentity("r"), language: .swift, text: "")
        let file = FileFlowDelta(
            comparison: FileComparison(old: snapshot, new: snapshot),
            entityChanges: [alpha, beta, gamma],
            functionDeltas: [alphaDelta]
        )
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [file],
            concerns: concerns
        )
    }
}
