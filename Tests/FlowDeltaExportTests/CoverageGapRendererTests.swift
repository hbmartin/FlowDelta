import FlowDeltaCore
import FlowDeltaExport
import XCTest

/// The coverage gap section summarizes untested changes and lists them by function with a 1-based `path:line`.
final class CoverageGapRendererTests: XCTestCase {
    private func node(
        _ id: String,
        _ label: String,
        line: Int?,
        _ status: CoverageStatus,
        state: DeltaState = .added
    ) -> NodeCoverage {
        NodeCoverage(id: StableID(rawValue: id), state: state, status: status, label: label, line: line)
    }

    private var report: FlowCoverageReport {
        FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            functions: [
                FunctionCoverage(
                    id: StableID(rawValue: "total"),
                    name: "Calc.total(_:)",
                    path: "Sources/Calc.swift",
                    nodes: [
                        node("n1", "for value in values", line: 2, .covered, state: .modified),
                        node("n2", "if value > 10", line: 3, .partiallyCovered),
                        node("n3", "sum += value * 2", line: 4, .uncovered),
                        node("n4", "after for", line: 8, .notApplicable),
                        node("n5", "log(sum,\n    level: .debug)", line: 9, .partiallyCovered, state: .affected)
                    ]
                ),
                FunctionCoverage(id: StableID(rawValue: "other"), name: "other()", path: "Sources/Other.swift", nodes: [
                    node("n6", "run()", line: 1, .unknown)
                ]),
                FunctionCoverage(id: StableID(rawValue: "main"), name: "main", path: "cmd/main.go", nodes: [
                    node("n7", "os.Exit(1)", line: 11, .uncovered)
                ])
            ],
            diagnostics: [
                CoverageDiagnostic(
                    code: .unmatchedFile,
                    path: "Sources/Other.swift",
                    message: "No coverage file matches Sources/Other.swift."
                ),
                CoverageDiagnostic(code: .staleFile, path: "Sources/Calc.swift", message: "Calc coverage is stale.")
            ]
        )
    }

    func testTextListsUntestedChangesByFunction() {
        XCTAssertEqual(CoverageGapRenderer().text(report), """
        Untested changes: 4 of 6 changed nodes
        • Calc.total(_:)
          Sources/Calc.swift:4  if value > 10  [added, partially covered]
          Sources/Calc.swift:5  sum += value * 2  [added, uncovered]
          Sources/Calc.swift:10  log(sum, level: .debug)  [affected, partially covered]
        • main
          cmd/main.go:12  os.Exit(1)  [added, uncovered]
        Coverage unknown for 1 changed node.
        Coverage warning: Calc coverage is stale.
        Coverage warning: No coverage file matches Sources/Other.swift.

        """)
    }

    func testMarkdownListsUntestedChangesByFunction() {
        XCTAssertEqual(CoverageGapRenderer().markdown(report), """
        ## Untested changes

        Untested changes: 4 of 6 changed nodes.

        ### `Calc.total(_:)`

        - `Sources/Calc.swift:4` `if value > 10` — added, partially covered
        - `Sources/Calc.swift:5` `sum += value * 2` — added, uncovered
        - `Sources/Calc.swift:10` `log(sum, level: .debug)` — affected, partially covered

        ### `main`

        - `cmd/main.go:12` `os.Exit(1)` — added, uncovered

        Coverage unknown for 1 changed node.

        > **Coverage warning:** Calc coverage is stale.
        >
        > **Coverage warning:** No coverage file matches Sources/Other.swift.

        """)
    }

    func testMarkdownEscapesDiagnosticMessages() {
        let report = FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            functions: [],
            diagnostics: [CoverageDiagnostic(
                code: .unmatchedFile,
                path: "src/my_file*.ts",
                message: #"No coverage file matches src/my_file*.ts <b> `x` [y](z) ~a~ a|b \."#
            )]
        )
        XCTAssertTrue(CoverageGapRenderer().markdown(report).hasSuffix(
            #"> **Coverage warning:** No coverage file matches src/my\_file\*.ts \<b\> \`x\` \[y\](z) \~a\~ a\|b \\."#
                + "\n"
        ))
        XCTAssertTrue(CoverageGapRenderer().text(report).contains(#"src/my_file*.ts <b> `x`"#))
    }

    func testFullyTestedReportsSayNoneAreUntested() {
        let tested = FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            functions: [FunctionCoverage(id: StableID(rawValue: "f"), name: "f", path: "a.py", nodes: [
                node("n", "return 1", line: 0, .covered)
            ])]
        )
        XCTAssertEqual(CoverageGapRenderer().text(tested), "Untested changes: 0 of 1 changed node\n")
        XCTAssertEqual(
            CoverageGapRenderer().markdown(tested),
            "## Untested changes\n\nUntested changes: 0 of 1 changed node.\n"
        )
    }

    func testLabelsCollapseWhitespaceTruncateAndKeepBackticksInCodeSpans() {
        let long = String(repeating: "x", count: 100)
        let report = FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            functions: [FunctionCoverage(id: StableID(rawValue: "f"), name: "`tick`", path: "a.js", nodes: [
                node("n1", "let s = `a`", line: 0, .uncovered),
                node("n2", long, line: 1, .uncovered),
                node("n3", String(repeating: "漢", count: 40), line: 2, .uncovered)
            ])]
        )
        let markdown = CoverageGapRenderer().markdown(report)
        XCTAssertTrue(markdown.contains("### `` `tick` ``"), markdown)
        XCTAssertTrue(markdown.contains("`` let s = `a` ``"), markdown)
        let text = CoverageGapRenderer().text(report)
        XCTAssertTrue(text.contains("  a.js:2  \(String(repeating: "x", count: 59))…  [added, uncovered]"), text)
        XCTAssertTrue(text.contains("  a.js:3  \(String(repeating: "漢", count: 29))…  [added, uncovered]"), text)
    }

    func testInterleavedFunctionsGroupByFirstUntestedLine() {
        let report = FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            functions: [
                FunctionCoverage(id: StableID(rawValue: "outer"), name: "outer", path: "a.swift", nodes: [
                    node("o1", "a()", line: 1, .uncovered),
                    node("o2", "c()", line: 9, .uncovered)
                ]),
                FunctionCoverage(id: StableID(rawValue: "inner"), name: "inner", path: "a.swift", nodes: [
                    node("i1", "b()", line: 5, .uncovered)
                ])
            ]
        )
        XCTAssertEqual(CoverageGapRenderer().text(report), """
        Untested changes: 3 of 3 changed nodes
        • outer
          a.swift:2  a()  [added, uncovered]
          a.swift:10  c()  [added, uncovered]
        • inner
          a.swift:6  b()  [added, uncovered]

        """)
    }
}
