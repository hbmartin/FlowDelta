import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class PullRequestCommentTests: XCTestCase {
    private typealias Fixture = InteropFixture

    func testStartsWithTheStickyMarkerAndSummarizesTheRevision() {
        let value = PullRequestCommentExporter().render(makeReport(functionCount: 2))

        XCTAssertTrue(value.hasPrefix("<!-- flowdelta:pr-comment -->\n## FlowDelta\n\n`base` → `target`\n\n"), value)
        XCTAssertTrue(
            value
                .contains(
                    "**2** source files · **0** added · **0** removed · **2** modified · **0** moved · **0** renamed"
                ),
            value
        )
        XCTAssertTrue(value.hasSuffix("\n"))
        XCTAssertEqual(PullRequestCommentExporter.marker, "<!-- flowdelta:pr-comment -->")
    }

    func testTriageTableListsOnlyChangedEntitiesWithEscapedPipes() {
        let piped = Fixture.change(
            old: Fixture.entity("or", path: "Sources/C.swift", lines: 0 ... 3),
            new: Fixture.entity("or", path: "Sources/C.swift", lines: 0 ... 3),
            kind: .unchanged
        )
        let renamed = EntityChange(
            kind: .renamed,
            old: Fixture.entity("a|b", path: "Sources/D.swift", lines: 0 ... 3),
            new: Fixture.entity("a|b", path: "Sources/D.swift", lines: 0 ... 3),
            confidence: nil
        )
        let base = makeReport(functionCount: 1)
        let report = Fixture.report(base.entityChanges + [piped, renamed], functions: base.functionDeltas)
        let value = PullRequestCommentExporter().render(report)

        XCTAssertTrue(
            value.contains("### Changed entities\n\n| Change | Entity | Path |\n| --- | --- | --- |\n"),
            value
        )
        XCTAssertTrue(value.contains("| modified | `f0()` | `Sources/F0.swift` |"), value)
        XCTAssertTrue(value.contains("| renamed | `a\\|b()` | `Sources/D.swift` |"), value)
        XCTAssertFalse(value.contains("`or()`"), value)
    }

    func testFunctionTableCountsEachChangedFunctionsNodeStates() {
        let value = PullRequestCommentExporter().render(makeReport(functionCount: 2))

        XCTAssertTrue(value.contains("""
        ### Functions

        | Function | Added | Removed | Modified | Affected |
        | --- | ---: | ---: | ---: | ---: |
        | `f0()` | 0 | 0 | 1 | 1 |
        | `f1()` | 1 | 0 | 2 | 1 |
        """), value)
    }

    func testDrawsScopedMermaidForTheMostChangedFunctions() {
        let value = PullRequestCommentExporter(diagramCount: 2).render(makeReport(functionCount: 4))

        XCTAssertEqual(value.components(separatedBy: "```mermaid\n---\nconfig:\n  layout: dagre\n---\n").count - 1, 2)
        let order = ["f3()", "f2()"].compactMap { value.range(of: "<summary><code>\($0)</code>")?.lowerBound }
        XCTAssertEqual(order.count, 2, value)
        XCTAssertEqual(order, order.sorted(), "The most changed function comes first")
        XCTAssertFalse(value.contains("<summary><code>f0()</code>"), value)
        XCTAssertTrue(value
            .contains("<summary><code>f3()</code>: 3 added, 0 removed, 4 modified, 1 affected</summary>"))
    }

    func testNamesInDiagramSummariesAreHTMLEscaped() {
        let change = Fixture.change(
            old: Fixture.entity("x", path: "A.swift", lines: 0 ... 3),
            new: SourceEntity(
                id: StableID(rawValue: "entity.x"),
                kind: .function,
                name: "x",
                qualifiedName: "x<T>(_: \"&\")",
                path: "A.swift",
                range: Fixture.range(0, 3),
                body: SyntaxNode(
                    id: StableID(rawValue: "body.x"),
                    kind: "statements",
                    range: Fixture.range(0),
                    text: ""
                )
            )
        )
        let function = Fixture.function(change, nodes: [Fixture.node("s", .modified, line: 1)])
        let value = PullRequestCommentExporter().render(Fixture.report([change], functions: [function]))

        XCTAssertTrue(value.contains("<summary><code>x&lt;T&gt;(_: &quot;&amp;&quot;)</code>"), value)
    }

    func testNotesHiddenNoiseAndATangledRevision() {
        let tidy = Fixture.change(
            old: Fixture.entity("tidy", lines: 0 ... 9),
            new: Fixture.entity("tidy", lines: 0 ... 9)
        )
        let tidyFunction = Fixture.function(tidy, nodes: [Fixture.node("t", .modified, line: 2, noise: .formatting)])
        let base = makeReport(functionCount: 2)
        let concerns = ["f0", "f1"].map { name in
            FlowConcern(
                id: StableID(rawValue: "concern.\(name)"),
                kind: .behavioral,
                title: name,
                memberIDs: [StableID(rawValue: "entity.\(name)")],
                links: []
            )
        }
        let report = Fixture.report(
            base.entityChanges + [tidy],
            functions: base.functionDeltas + [tidyFunction],
            concerns: concerns
        )
        let value = PullRequestCommentExporter().render(
            report,
            options: FlowDeltaExportOptions(noise: .hideFormatting, groupByConcern: true)
        )

        XCTAssertTrue(value.contains("> Noise: 1 node change hidden (hide-formatting).\n"), value)
        XCTAssertTrue(value.contains("> Tangled revision: 2 separate behavioral concerns.\n"), value)
        XCTAssertTrue(value.contains("| modified | `tidy()` |"), "Entity changes are listed whatever the noise")
        XCTAssertFalse(value.contains("| `tidy()` | 0 |"), "A function whose change is all hidden noise has no row")
    }

    func testStaysWithinTheBudgetAndNotesWhatItLeftOut() {
        let report = makeReport(functionCount: 3000)
        let exporter = PullRequestCommentExporter()
        let value = exporter.render(report)

        XCTAssertLessThanOrEqual(value.utf16.count, 60000)
        XCTAssertGreaterThan(value.utf16.count, 55000, "The budget is used")
        let shown = value.components(separatedBy: "\n").count { $0.hasPrefix("| modified |") }
        XCTAssertTrue(value.contains("\n\n… \(3000 - shown) more entities\n"), value.suffix(500).description)
        XCTAssertTrue(value.contains("\n\n… 3000 more functions\n"), value.suffix(500).description)
        XCTAssertTrue(value.contains("\n\n… 3 more diagrams\n"), value.suffix(500).description)
        XCTAssertEqual(exporter.render(report), value, "Deterministic")
    }

    func testSmallerBudgetsKeepEarlierSectionsFirst() {
        let value = PullRequestCommentExporter(maximumCharacters: 2000).render(makeReport(functionCount: 60))

        XCTAssertLessThanOrEqual(value.utf16.count, 2000)
        XCTAssertTrue(value.contains("| modified | `f0()` |"), value)
        XCTAssertTrue(value.contains("more entities\n"), value)
        XCTAssertTrue(value.contains("more diagrams\n"), value)
    }

    func testARevisionWithoutChangesSaysSo() {
        let value = PullRequestCommentExporter().render(Fixture.report([]))

        XCTAssertTrue(value.hasSuffix("No entity changes.\n"), value)
        XCTAssertFalse(value.contains("###"), value)
    }

    // MARK: Fixture

    /// Functions `f0()` … in Sources/F0.swift …; function `i` has `i % 4` added nodes, `i % 4 + 1` modified nodes and
    /// one affected node.
    private func makeReport(functionCount: Int) -> RevisionFlowDeltaReport {
        let pairs = (0 ..< functionCount).map { index -> (EntityChange, FunctionFlowDelta) in
            let path = "Sources/F\(index).swift"
            let change = Fixture.change(
                old: Fixture.entity("f\(index)", path: path, lines: 0 ... 40),
                new: Fixture.entity("f\(index)", path: path, lines: 0 ... 40)
            )
            var nodes = (0 ..< index % 4).map { Fixture.node("f\(index).add\($0)", .added, line: 1 + $0) }
            nodes += (0 ... index % 4).map { Fixture.node("f\(index).mod\($0)", .modified, line: 10 + $0) }
            nodes.append(Fixture.node("f\(index).use", .affected, line: 30, triggers: ["f\(index).mod0"]))
            nodes.append(Fixture.node("f\(index).kept", .retained, line: 31))
            return (change, Fixture.function(change, nodes: nodes))
        }
        return Fixture.report(pairs.map(\.0), functions: pairs.map(\.1))
    }
}
