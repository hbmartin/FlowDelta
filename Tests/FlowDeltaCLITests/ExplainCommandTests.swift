@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class ExplainCommandTests: XCTestCase {
    func testFunctionLocationAndNodeQueriesExplainInEveryFormat() throws {
        let fixture = try shopFixture()
        let report = try fixture.report(["HEAD~1"])
        let explainer = FlowExplainer(report: report)

        let function = fixture.run(["explain", "--function", "Cart.total", "HEAD~1"])
        XCTAssertEqual(function.status, 0, function.error)
        XCTAssertEqual(
            function.output,
            try ExplanationRenderer().text(explainer.explain(.function(name: "Cart.total")))
        )
        XCTAssertEqual(function.error, "")

        let location = try explainer.explain(.location(path: "Shop.swift", line: 6))
        let node = try XCTUnwrap(location.node)
        XCTAssertEqual(node.label, "return 0")
        let markdown = fixture.run(["explain", "--at", "Shop.swift:6", "--format", "markdown", "HEAD~1", "HEAD"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        XCTAssertEqual(markdown.output, ExplanationRenderer().markdown(location))

        let json = fixture.run(["explain", "--node", node.id.rawValue, "--format", "json", "HEAD~1..HEAD"])
        XCTAssertEqual(json.status, 0, json.error)
        XCTAssertEqual(try decode(FlowExplanation.self, from: json.output), try explainer.explain(.node(id: node.id)))
    }

    func testBaseAndTargetReadTheLineOnThatSide() throws {
        let fixture = try shopFixture()
        let base = fixture.run(["explain", "--at", "./Shop.swift:5", "--base", "--format", "json", "HEAD~1"])
        XCTAssertEqual(base.status, 0, base.error)
        let explanation = try decode(FlowExplanation.self, from: base.output)
        XCTAssertEqual(explanation.side, .base)
        XCTAssertEqual(explanation.query, .location(path: "Shop.swift", line: 5, side: .base))

        let target = fixture.run(["explain", "--at", "Shop.swift:5", "--target", "--format", "json", "HEAD~1"])
        XCTAssertEqual(target.status, 0, target.error)
        XCTAssertEqual(try decode(FlowExplanation.self, from: target.output).side, .target)
    }

    func testCoverageAndPathsAddTheNodesCoverageAndChangedPaths() throws {
        let fixture = try shopFixture()
        try fixture.write(Self.lcov, to: "lcov.info")
        let report = try fixture.report(["HEAD~1"])
        let data = try CoverageFormat.lcov.parse(Self.lcov)
        let options = FlowExplainOptions(
            coverage: FlowCoverageReport(report: report, coverage: data),
            coverageData: data,
            paths: FlowPathDeltaReport(report: FlowNoiseFilter.apply(.showAll, to: report))
        )
        let expected = try FlowExplainer(report: report, options: options)
            .explain(.location(path: "Shop.swift", line: 6))
        XCTAssertEqual(expected.node?.coverage?.status, .uncovered)
        XCTAssertNotNil(expected.node?.paths)

        let result = fixture.run([
            "explain", "--at", "Shop.swift:6", "--coverage", "lcov.info", "--coverage-format", "lcov", "--paths",
            "--format", "json", "HEAD~1"
        ])
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(try decode(FlowExplanation.self, from: result.output), expected)

        let text = fixture.run(["explain", "--at", "Shop.swift:6", "--coverage", "lcov.info", "--paths", "HEAD~1"])
        XCTAssertEqual(text.output, ExplanationRenderer().text(expected))
    }

    func testStaleCoverageSaysWhyTheNodesCoverageIsUnknown() throws {
        let fixture = try shopFixture()
        try fixture.write(Self.baseLCOV, to: "base.info")
        let report = try fixture.report(["HEAD~1"])
        let data = try CoverageFormat.lcov.parse(Self.baseLCOV)
        let options = FlowExplainOptions(
            coverage: FlowCoverageReport(report: report, coverage: data),
            coverageData: data
        )
        let expected = try FlowExplainer(report: report, options: options)
            .explain(.location(path: "Shop.swift", line: 6))
        let reason = "Coverage for Shop.swift (Shop.swift) records a checksum for line 5 that differs from the line's "
            + "at the target revision. The coverage is stale, so the file's changes have unknown coverage."
        XCTAssertEqual(expected.node?.coverage, FlowExplainNodeCoverage(status: .unknown, reason: reason))

        let json = fixture.run([
            "explain",
            "--at",
            "Shop.swift:6",
            "--coverage",
            "base.info",
            "--format",
            "json",
            "HEAD~1"
        ])
        XCTAssertEqual(json.status, 0, json.error)
        XCTAssertEqual(try decode(FlowExplanation.self, from: json.output), expected)

        let text = fixture.run(["explain", "--at", "Shop.swift:6", "--coverage", "base.info", "HEAD~1"])
        XCTAssertEqual(text.status, 0, text.error)
        XCTAssertEqual(text.output, ExplanationRenderer().text(expected))
        XCTAssertTrue(text.output.contains("├─ Coverage: unknown. \(reason)\n"), text.output)
    }

    func testQueriesThatMatchNothingOrSeveralThingsListCandidatesAndExitWith1() throws {
        let fixture = try shopFixture()
        let ambiguous = fixture.run(["explain", "--function", "total", "HEAD~1"])
        XCTAssertEqual(ambiguous.status, 1)
        XCTAssertEqual(ambiguous.error, """
        Error: `total` matches 2 functions:
          Cart.total() in Shop.swift:4
          Order.total() in Shop.swift:20

        """)
        XCTAssertEqual(ambiguous.output, "")

        let missing = fixture.run(["explain", "--at", "Other.swift:3", "HEAD~1"])
        XCTAssertEqual(missing.status, 1)
        XCTAssertEqual(missing.error, "Error: Nothing in the delta matches Other.swift:3.\n")

        let node = fixture.run(["explain", "--node", "0000", "HEAD~1"])
        XCTAssertEqual(node.status, 1)
        XCTAssertEqual(node.error, "Error: Nothing in the delta matches node 0000.\n")
    }

    func testALookupMissAfterAFailedAnalysisReportsTheFailureFirst() throws {
        let fixture = try shopFixture()
        try fixture.write(unanalyzableSwiftFile, to: "Big.swift")
        try fixture.commit("big")

        for (query, miss) in [(["--function", "big"], "`big`"), (["--at", "Big.swift:3"], "Big.swift:3")] {
            let result = fixture.run(["explain"] + query + ["HEAD~2"])
            XCTAssertEqual(result.status, 1, "\(query)")
            let expected = """
            Analysis failed in Big.swift: Could not analyze Big.swift: nodeLimitExceeded(limit: 100000).
            Error: Nothing in the delta matches \(miss).

            """
            XCTAssertEqual(result.error, expected, "\(query)")
            XCTAssertEqual(result.output, "", "\(query)")
        }
    }

    func testReportReadsASavedAnalysisWithoutGit() throws {
        let fixture = try shopFixture()
        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        let direct = fixture.run(["explain", "--function", "Cart.total", "--noise", "hide-cosmetic", "HEAD~1"])
        XCTAssertEqual(direct.status, 0, direct.error)

        let replay = try runWithoutGit(
            ["explain", "--function", "Cart.total", "--noise", "hide-cosmetic", "--report", saved],
            in: temporaryDirectory()
        )
        XCTAssertEqual(replay.status, 0, replay.error)
        XCTAssertEqual(replay.output, direct.output)
    }

    func testALocationWithAColumnIsAUsageErrorThatSaysSo() throws {
        let result = try runWithoutGit(["explain", "--at", "./Shop.swift:4:9", "HEAD~1"], in: temporaryDirectory())
        XCTAssertEqual(result.status, 64)
        XCTAssertTrue(
            result.error.hasPrefix(
                "Error: --at ./Shop.swift:4:9 has a column, which explain does not take. Give path:line, "
                    + "such as Shop.swift:4.\n"
            ),
            result.error
        )
    }

    func testUsageErrorsExitWith64() throws {
        let directory = try temporaryDirectory()
        for arguments in [
            ["explain", "HEAD~1"],
            ["explain", "--function", "total", "--node", "abc", "HEAD~1"],
            ["explain", "--at", "Shop.swift", "HEAD~1"],
            ["explain", "--at", "Shop.swift:0", "HEAD~1"],
            ["explain", "--at", ":4", "HEAD~1"],
            ["explain", "--at", "Shop.swift:4:9", "HEAD~1"],
            ["explain", "--function", "total", "--base", "HEAD~1"],
            ["explain", "--at", "Shop.swift:4", "--base", "--target", "HEAD~1"],
            ["explain", "--function", "total", "--coverage-root", "/build", "HEAD~1"],
            ["explain", "--function", "total", "--report", "report.json", "HEAD~1"],
            ["explain", "--function", "total", "--format", "table", "HEAD~1"],
            ["explain", "--function", "total"]
        ] {
            let result = runWithoutGit(arguments, in: directory)
            XCTAssertEqual(result.status, 64, "\(arguments): \(result.error)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    /// A repository whose last commit adds an early return to `Cart.total()` and `Order.total()`.
    private func shopFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write(Self.shop(guardLines: ""), to: "Shop.swift")
        try fixture.commit("base")
        try fixture.write(
            Self.shop(guardLines: "        if items.isEmpty {\n            return 0\n        }\n"),
            to: "Shop.swift"
        )
        try fixture.commit("target")
        return fixture
    }

    private static func shop(guardLines: String) -> String {
        """
        struct Cart {
            var items: [Int]

            func total() -> Int {
        \(guardLines)        var sum = 0
                for item in items {
                    sum += item
                }
                return sum
            }
        }

        struct Order {
            var items: [Int]
            var count: Int { items.count }

            func total() -> Int {
        \(guardLines)        return count
            }
        }

        """
    }

    /// Coverage of the base `Shop.swift`, with lcov's line checksums, which the target's early return invalidates.
    private static let baseLCOV = """
    TN:
    SF:Shop.swift
    DA:5,3,/QeJDJ4a/Iy/OAROSk2oWA
    DA:6,3,V3P3dD4G/aHeKjLaMMuHkQ
    DA:7,5,qqY4L6Mnyp7j6HmXSLV01w
    DA:9,3,kYiLFhfPLtEm7FvFLE+JoA
    end_of_record

    """

    /// Coverage of the target `Shop.swift` in which `Cart.total()`'s early return never ran.
    private static let lcov = """
    TN:
    SF:Shop.swift
    DA:5,3
    DA:6,0
    DA:8,3
    DA:9,3
    DA:10,5
    DA:12,3
    end_of_record

    """
}
