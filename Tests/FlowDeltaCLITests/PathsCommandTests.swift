@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class PathsCommandTests: XCTestCase {
    func testTextMarkdownAndJSONListThePathsOfEveryChangedFunction() throws {
        let fixture = try gradesFixture()
        let report = try fixture.report(["HEAD~1"])
        let expected = FlowPathDeltaReport(report: FlowNoiseFilter.apply(.showAll, to: report))
        XCTAssertGreaterThan(expected.count(of: .added), 0)

        let text = fixture.run(["paths", "HEAD~1"])
        XCTAssertEqual(text.status, 0, text.error)
        XCTAssertEqual(text.output, PathDeltaRenderer().text(expected))
        XCTAssertTrue(text.output.contains("grade(score: Int)"), text.output)
        XCTAssertEqual(text.error, "")

        let markdown = fixture.run(["paths", "--format", "markdown", "HEAD~1", "HEAD"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        XCTAssertEqual(markdown.output, PathDeltaRenderer().markdown(expected))

        let json = fixture.run(["paths", "--format", "json", "HEAD~1..HEAD"])
        XCTAssertEqual(json.status, 0, json.error)
        XCTAssertEqual(try decode(FlowPathDeltaReport.self, from: json.output), expected)
    }

    func testFunctionNarrowsThePathsAndLimitCapsThem() throws {
        let fixture = try gradesFixture()
        let json = fixture.run(["paths", "--format", "json", "--function", "grade", "HEAD~1"])
        XCTAssertEqual(json.status, 0, json.error)
        let narrowed = try decode(FlowPathDeltaReport.self, from: json.output)
        XCTAssertEqual(narrowed.functions.map(\.displayName), ["grade(score: Int)"])
        let total = narrowed.functions[0].changeCounts.total
        XCTAssertGreaterThan(total, 1)

        let limited = fixture.run(["paths", "--format", "json", "--function", "grade", "--limit", "1", "HEAD~1"])
        XCTAssertEqual(limited.status, 0, limited.error)
        let capped = try decode(FlowPathDeltaReport.self, from: limited.output)
        XCTAssertEqual(capped.functions[0].paths.count, 1)
        XCTAssertEqual(capped.functions[0].changeCounts.total, total)
        XCTAssertTrue(capped.functions[0].truncated)
    }

    func testFunctionIsPickedFromTheReportAsAnalyzedThenShownUnderTheNoisePolicy() throws {
        let fixture = try temporaryGitFixture()
        let source = "function f(a, b) {\n    let total=a+b;\n    use(total);\n    return 1;\n}\n\n"
            + "function g() {\n    return 1;\n}\n"
        try fixture.write(source, to: "f.js")
        try fixture.commit("base")
        try fixture.write(
            source.replacingOccurrences(of: "total=a+b;", with: "total = a + b;")
                .replacingOccurrences(of: "return 1;", with: "return 2;"),
            to: "f.js"
        )
        try fixture.commit("target")
        let report = try fixture.report(["HEAD~1"])
        let function = try XCTUnwrap(report.functionDeltas.first { $0.displayName.hasPrefix("f(") })
        let shown = FlowNoiseFilter.apply(.hideCosmetic, to: function)
        XCTAssertFalse(shown.hiddenNodeIDs.isEmpty)

        let result = fixture.run(["paths", "--format", "json", "--function", "f", "--noise", "hide-cosmetic", "HEAD~1"])
        XCTAssertEqual(result.status, 0, result.error)
        let narrowed = try decode(FlowPathDeltaReport.self, from: result.output)
        XCTAssertEqual(narrowed.functions, [FlowPathDelta(function: shown.function, options: FlowPathOptions())])
        let everything = PathsCommand.paths(of: report, noise: .hideCosmetic)
        XCTAssertEqual(everything.functions.filter { $0.id == function.id }, narrowed.functions)
    }

    func testAFunctionNameThatMatchesNothingOrSeveralFunctionsListsCandidates() throws {
        let fixture = try gradesFixture()
        let missing = fixture.run(["paths", "--function", "nothing", "HEAD~1"])
        XCTAssertEqual(missing.status, 1)
        XCTAssertEqual(missing.error, "Error: Nothing in the delta matches `nothing`.\n")
        XCTAssertEqual(missing.output, "")

        let ambiguous = fixture.run(["paths", "--function", "total", "HEAD~1"])
        XCTAssertEqual(ambiguous.status, 1)
        XCTAssertEqual(ambiguous.error, """
        Error: `total` matches 2 functions:
          Cart.total() in Shop.swift:17
          Order.total() in Shop.swift:26

        """)
    }

    func testALookupMissAfterAFailedAnalysisReportsTheFailureFirst() throws {
        let fixture = try gradesFixture()
        try fixture.write(unanalyzableSwiftFile, to: "Big.swift")
        try fixture.commit("big")

        let missing = fixture.run(["paths", "--function", "big", "HEAD~2"])
        XCTAssertEqual(missing.status, 1)
        XCTAssertEqual(missing.error, """
        Analysis failed in Big.swift: Could not analyze Big.swift: nodeLimitExceeded(limit: 100000).
        Error: Nothing in the delta matches `big`.

        """)
        XCTAssertEqual(missing.output, "")
    }

    func testReportReadsASavedAnalysisWithoutGit() throws {
        let fixture = try gradesFixture()
        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        let direct = fixture.run(["paths", "--format", "markdown", "--noise", "hide-cosmetic", "HEAD~1"])
        XCTAssertEqual(direct.status, 0, direct.error)

        let replay = try runWithoutGit(
            ["paths", "--report", saved, "--format", "markdown", "--noise", "hide-cosmetic"],
            in: temporaryDirectory()
        )
        XCTAssertEqual(replay.status, 0, replay.error)
        XCTAssertEqual(replay.output, direct.output)
    }

    func testOutputWritesTheDocumentToAFile() throws {
        let fixture = try gradesFixture()
        let result = fixture.run(["paths", "-o", "paths.txt", "HEAD~1"])
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(result.output, "")
        let written = try String(contentsOf: fixture.directory.appending(path: "paths.txt"), encoding: .utf8)
        XCTAssertEqual(written, fixture.run(["paths", "HEAD~1"]).output)
    }

    func testUsageErrorsExitWith64() throws {
        let directory = try temporaryDirectory()
        for arguments in [
            ["paths"],
            ["paths", "--format", "table", "HEAD~1"],
            ["paths", "--limit", "0", "HEAD~1"],
            ["paths", "--report", "report.json", "HEAD~1"],
            ["paths", "--jobs", "0", "HEAD~1"],
            ["paths", "--function", "", "HEAD~1"]
        ] {
            let result = runWithoutGit(arguments, in: directory)
            XCTAssertEqual(result.status, 64, "\(arguments): \(result.error)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    /// A repository whose last commit adds a branch to `grade(score:)`, adds a path to both `total()` functions and
    /// changes `label()`'s only path.
    private func gradesFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write(Self.shop(gradeBranches: false, labelText: "x", totals: ""), to: "Shop.swift")
        try fixture.commit("base")
        try fixture.write(Self.shop(
            gradeBranches: true,
            labelText: "y",
            totals: "        if items.isEmpty {\n            return 0\n        }\n"
        ), to: "Shop.swift")
        try fixture.commit("target")
        return fixture
    }

    private static func shop(gradeBranches: Bool, labelText: String, totals: String) -> String {
        let middle = gradeBranches ? "    if score > 80 {\n        return \"B\"\n    }\n" : ""
        return """
        func grade(score: Int) -> String {
            if score > 90 {
                return "A"
            }
        \(middle)    return "C"
        }

        func label() -> String {
            return "\(labelText)"
        }

        struct Cart {
            var items: [Int]
            func total() -> Int {
        \(totals)        return items.count
            }
        }
        struct Order {
            var items: [Int]
            func total() -> Int {
        \(totals)        return items.count
            }
        }

        """
    }
}
