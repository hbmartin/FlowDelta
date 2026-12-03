@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class JSONDetailTests: XCTestCase {
    func testJSONDetailDefaultsToFullAndIsAUsageErrorWhenUnknown() throws {
        let plain = try XCTUnwrap(FlowDeltaCommand.parseAsRoot(["base"]) as? AnalyzeCommand)
        XCTAssertEqual(plain.output.jsonDetail, .full)
        let summary = try XCTUnwrap(
            FlowDeltaCommand.parseAsRoot(["--json-detail", "summary", "base"]) as? AnalyzeCommand
        )
        XCTAssertEqual(summary.output.jsonDetail, .summary)

        let harness = CommandHarness()
        XCTAssertEqual(harness.run(["--json-detail", "brief", "base"]), 64)
        XCTAssertTrue(harness.standardError.text.contains("--json-detail"), harness.standardError.text)
    }

    func testSummaryDetailAppliesToEveryJSONOutputAndLeavesTheDefaultFull() throws {
        let fixture = try reviewFixture()
        let output = try temporaryDirectory()
        let harness = fixture.harness()
        let arguments = [
            "-C", fixture.directory.path, "--format", "json", "--json-detail", "summary",
            "--emit", "json=\(output.path)/emitted.json", "--emit", "table=\(output.path)/table.txt", "HEAD~1", "HEAD"
        ]
        XCTAssertEqual(harness.run(arguments), 0, harness.standardError.text)

        let full = try savedFullReport(fixture)
        let expected = try FlowDeltaReportExporter().jsonSummary(full)
        XCTAssertEqual(harness.standardOutput.text, expected)
        XCTAssertEqual(try String(contentsOf: output.appending(path: "emitted.json"), encoding: .utf8), expected)
        XCTAssertTrue(expected.contains("\"detail\" : \"summary\""))
        XCTAssertEqual(
            try String(contentsOf: output.appending(path: "table.txt"), encoding: .utf8),
            try FlowDeltaReportExporter().render(full, format: .table, options: OutputOptions.parse([]).exportOptions)
        )
        XCTAssertLessThan(expected.utf8.count * 3, try FlowDeltaReportExporter().json(full).utf8.count)
    }

    /// On a real analysis with noise, rewrites, a reorder and real changes, a saved summary renders the same tables
    /// and trips the same gates as the saved full report.
    func testASavedSummaryRendersTheTablesAndGatesOfTheFullReport() throws {
        let fixture = try reviewFixture()
        let (full, summary) = try saveBothDetails(fixture)
        let functions = try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(contentsOf: summary))
            .files.flatMap(\.functions)
        let shapes = functions.map { "\($0.name) \($0.noise?.displayName ?? "real") edges:\($0.edges.count)" }
        // A rewrite with changed edges and a reorder are where a summary could get the gate wrong.
        let expected = [
            "added() real edges:2",
            "check(_ x: Int) real edges:0",
            "gone() real edges:2",
            "inline(_ x: Int) rewrite edges:3",
            "order() real edges:6",
            "total(_ values: [Int]) rewrite edges:0"
        ]
        XCTAssertEqual(shapes, expected)
        for options in [[], ["--group-by-concern"], ["--show-unchanged"], ["--width", "70", "--color", "always"]] {
            let fromFull = fixture.harness()
            XCTAssertEqual(fromFull.run(["--report", full.path] + options), 0, fromFull.standardError.text)
            let fromSummary = fixture.harness()
            XCTAssertEqual(fromSummary.run(["--report", summary.path] + options), 0, fromSummary.standardError.text)
            XCTAssertEqual(fromSummary.standardOutput.text, fromFull.standardOutput.text, "\(options)")
            XCTAssertTrue(fromFull.standardOutput.text.contains("MODIFIED"), fromFull.standardOutput.text)
        }
        var tripped: [FlowDeltaGate.Condition] = []
        for condition in FlowDeltaGate.Condition.allCases {
            let arguments = ["--fail-on", condition.rawValue]
            let fromFull = fixture.harness()
            let status = fromFull.run(["--report", full.path] + arguments)
            let fromSummary = fixture.harness()
            XCTAssertEqual(fromSummary.run(["--report", summary.path] + arguments), status, condition.rawValue)
            XCTAssertEqual(fromSummary.standardError.text, fromFull.standardError.text, condition.rawValue)
            if status == 2 {
                tripped.append(condition)
            }
        }
        XCTAssertEqual(tripped, [.added, .removed, .modified, .affected, .behavioral, .tangled, .any])
    }

    /// On a real analysis of a switch whose case patterns change, the summary keeps both sides of each modified case
    /// edge, and reads back to the full report's tables and gates.
    func testASavedSummaryWithModifiedEdgesRendersAndGatesAsTheFullReport() throws {
        let fixture = try temporaryGitFixture()
        let base = """
        func pick(_ x: Int) -> Int {
            switch x {
            case 1:
                return 10
            case 3:
                return 30
            default:
                return 0
            }
        }

        """
        try fixture.write(base, to: "Pick.swift")
        try fixture.commit("base")
        let target = base.replacingOccurrences(of: "case 1:", with: "case 2:")
            .replacingOccurrences(of: "case 3:", with: "case  3:")
        try fixture.write(target, to: "Pick.swift")
        try fixture.commit("target")
        let (full, summary) = try saveBothDetails(fixture)
        let edges = try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(contentsOf: summary))
            .files.flatMap(\.functions).flatMap(\.edges)
        let modified = edges.filter { $0.state == .modified }
        XCTAssertFalse(modified.isEmpty, "\(edges)")
        for edge in modified {
            XCTAssertNotNil(edge.oldSource, edge.id.rawValue)
            XCTAssertNotNil(edge.oldTarget, edge.id.rawValue)
        }
        XCTAssertTrue(modified.contains { $0.oldLabel != $0.label }, "\(modified)")
        for options in [[], ["--group-by-concern"], ["--show-unchanged"]] {
            let fromFull = fixture.harness()
            XCTAssertEqual(fromFull.run(["--report", full.path] + options), 0, fromFull.standardError.text)
            let fromSummary = fixture.harness()
            XCTAssertEqual(fromSummary.run(["--report", summary.path] + options), 0, fromSummary.standardError.text)
            XCTAssertEqual(fromSummary.standardOutput.text, fromFull.standardOutput.text, "\(options)")
        }
        for condition in FlowDeltaGate.Condition.allCases {
            let arguments = ["--fail-on", condition.rawValue]
            let fromFull = fixture.harness()
            let status = fromFull.run(["--report", full.path] + arguments)
            let fromSummary = fixture.harness()
            XCTAssertEqual(fromSummary.run(["--report", summary.path] + arguments), status, condition.rawValue)
            XCTAssertEqual(fromSummary.standardError.text, fromFull.standardError.text, condition.rawValue)
        }
    }

    func testASavedSummaryNamesWhatNeedsFullDetail() throws {
        let fixture = try reviewFixture()
        let (_, summary) = try saveBothDetails(fixture)
        let output = try temporaryDirectory()
        let coverage = output.appendingPathComponent("coverage.lcov")
        try "SF:Review.swift\nDA:1,1\nend_of_record\n".write(to: coverage, atomically: true, encoding: .utf8)
        for arguments in [
            ["--format", "json"],
            ["--format", "json", "--json-detail", "summary"],
            ["--format", "markdown"],
            ["--format", "mermaid"],
            ["--emit", "sarif=\(output.path)/out.sarif"],
            ["--walkthrough"],
            ["--noise", "hide-formatting"],
            ["--paths"],
            ["--coverage", coverage.path]
        ] {
            let harness = fixture.harness()
            XCTAssertEqual(harness.run(["--report", summary.path] + arguments), 1, "\(arguments)")
            let error = harness.standardError.text
            XCTAssertTrue(error.hasPrefix("Error: \(summary.path) is a summary report"), error)
            XCTAssertTrue(error.contains("--json-detail full"), error)
            for command in ["--paths", "--coverage", "explain", "paths", "interdiff", "stack"] {
                XCTAssertTrue(error.contains(command), "\(command): \(error)")
            }
            XCTAssertEqual(harness.standardOutput.text, "", "\(arguments)")
        }
        for arguments in [
            ["paths", "--report", summary.path],
            ["explain", "--function", "check", "--report", summary.path],
            ["stack", "--report", summary.path],
            ["interdiff", "--from-report", summary.path, "--to-report", summary.path]
        ] {
            let harness = fixture.harness()
            XCTAssertEqual(harness.run(arguments), 1, "\(arguments)")
            let error = harness.standardError.text
            XCTAssertTrue(error.hasPrefix("Error: \(summary.path) is a summary report"), "\(arguments): \(error)")
            XCTAssertEqual(harness.standardOutput.text, "", "\(arguments)")
        }
        let loader = ReportLoader(context: fixture.harness().context)
        let decoded = try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: Data(contentsOf: summary))
        XCTAssertEqual(try loader.load(summary.path, allowingSummary: true), decoded.report)
        XCTAssertThrowsError(try loader.load(summary.path)) {
            XCTAssertEqual($0 as? ReportLoaderError, .summary(path: summary.path))
        }
        XCTAssertThrowsError(try loader.load(summary.path, allowingSummary: false)) {
            XCTAssertEqual($0 as? ReportLoaderError, .summary(path: summary.path))
        }
    }

    /// A summary written under a noise filter, or one that does not say which policy it was written under, lacks
    /// the changes the filter hid, so reading it back as `show-all` would understate them. It is refused, gate
    /// included, and a summary written under `show-all` still reads back.
    func testASummaryWrittenUnderANoiseFilterIsNotReadBack() throws {
        let fixture = try reviewFixture()
        let output = try temporaryDirectory()
        var saved: [FlowNoisePolicy: URL] = [:]
        for policy in FlowNoisePolicy.allCases {
            let path = output.appending(path: "\(policy.rawValue).json")
            let harness = fixture.harness()
            let arguments = [
                "-C", fixture.directory.path, "--format", "json", "--json-detail", "summary", "--noise",
                policy.rawValue, "-o", path.path, "HEAD~1", "HEAD"
            ]
            XCTAssertEqual(harness.run(arguments), 0, harness.standardError.text)
            saved[policy] = path
        }
        let showAll = try XCTUnwrap(saved[.showAll])
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: showAll)) as? [String: Any]
        )
        XCTAssertEqual(object["noisePolicy"] as? String, "show-all")
        object["noisePolicy"] = nil
        let unrecorded = output.appending(path: "unrecorded.json")
        try JSONSerialization.data(withJSONObject: object).write(to: unrecorded)

        let loader = ReportLoader(context: fixture.harness().context)
        XCTAssertNoThrow(try loader.load(showAll.path, allowingSummary: true))
        for policy in [FlowNoisePolicy.hideFormatting, .hideCosmetic] {
            let path = try XCTUnwrap(saved[policy]).path
            for arguments in [[], ["--fail-on", "behavioral"], ["--fail-on", "any"]] {
                let harness = fixture.harness()
                XCTAssertEqual(harness.run(["--report", path] + arguments), 1, "\(policy) \(arguments)")
                let error = harness.standardError.text
                XCTAssertTrue(
                    error.hasPrefix("Error: \(path) is a summary written with --noise \(policy.rawValue)"),
                    error
                )
                XCTAssertTrue(error.contains("only a summary written with --noise show-all"), error)
                XCTAssertEqual(harness.standardOutput.text, "")
            }
            XCTAssertThrowsError(try loader.load(path, allowingSummary: true)) {
                XCTAssertEqual($0 as? ReportLoaderError, .filteredSummary(path: path, noise: policy))
            }
        }
        let harness = fixture.harness()
        XCTAssertEqual(harness.run(["--report", unrecorded.path, "--fail-on", "behavioral"]), 1)
        let error = harness.standardError.text
        XCTAssertTrue(
            error.hasPrefix("Error: \(unrecorded.path) is a summary that does not record its --noise policy"),
            error
        )
        XCTAssertThrowsError(try loader.load(unrecorded.path, allowingSummary: true)) {
            XCTAssertEqual($0 as? ReportLoaderError, .filteredSummary(path: unrecorded.path, noise: nil))
        }
    }

    func testOutputsThatRenderFromASummary() throws {
        func reads(_ arguments: [String]) throws -> Bool {
            try OutputOptions.parse(arguments).rendersFromSummary
        }
        XCTAssertTrue(try reads([]))
        XCTAssertTrue(try reads(["--group-by-concern", "--show-unchanged", "--emit", "table=t.txt", "-o", "x.txt"]))
        XCTAssertFalse(try reads(["--walkthrough"]))
        XCTAssertFalse(try reads(["--noise", "hide-cosmetic"]))
        for format in CLIExportFormat.allCases where format != .table {
            XCTAssertFalse(try reads(["--format", format.rawValue]), format.rawValue)
            XCTAssertFalse(try reads(["--emit", "\(format.rawValue)=out"]), format.rawValue)
        }
    }

    // MARK: - Fixtures

    /// A base commit and a target that reformats one function, inlines a local, rewrites an assignment, swaps two
    /// statements, changes a condition, adds a function and removes another.
    private func reviewFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write(
            """
            func spacing(_ x: Int) -> Int {
                let y = x + 1
                return y
            }

            func inline(_ x: Int) -> Int {
                let y = x * 2
                return y
            }

            func total(_ values: [Int]) -> Int {
                var sum = 0
                for value in values {
                    sum = sum + value
                }
                return sum
            }

            func order() {
                print("one")
                print("two")
            }

            func check(_ x: Int) -> Int {
                var result = 0
                if x > 0 {
                    result = 1
                }
                return result + x
            }

            func gone() -> Int { 0 }

            """,
            to: "Review.swift"
        )
        try fixture.commit("base")
        try fixture.write(
            """
            func spacing(_ x: Int) -> Int {
                let y = x  +  1
                return y
            }

            func inline(_ x: Int) -> Int {
                return x * 2
            }

            func total(_ values: [Int]) -> Int {
                var sum = 0
                for value in values {
                    sum += value
                }
                return sum
            }

            func order() {
                print("two")
                print("one")
            }

            func check(_ x: Int) -> Int {
                var result = 0
                if x > 1 {
                    result = 1
                }
                return result + x
            }

            func added() -> Int { 1 }

            """,
            to: "Review.swift"
        )
        try fixture.commit("target")
        return fixture
    }

    /// The full report of the fixture's last commit, as `--format json` writes it.
    private func savedFullReport(_ fixture: GitFixture) throws -> RevisionFlowDeltaReport {
        let harness = fixture.harness()
        XCTAssertEqual(
            harness.run(["-C", fixture.directory.path, "--format", "json", "HEAD~1", "HEAD"]),
            0,
            harness.standardError.text
        )
        return try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(harness.standardOutput.text.utf8))
            .report
    }

    /// Saves the fixture's last commit with each JSON detail and returns the full and summary files.
    private func saveBothDetails(_ fixture: GitFixture) throws -> (full: URL, summary: URL) {
        let output = try temporaryDirectory()
        let full = output.appending(path: "full.json")
        let summary = output.appending(path: "summary.json")
        for (path, detail) in [(full, "full"), (summary, "summary")] {
            let harness = fixture.harness()
            let arguments = [
                "-C", fixture.directory.path, "--format", "json", "-o", path.path, "--json-detail", detail,
                "HEAD~1", "HEAD"
            ]
            XCTAssertEqual(harness.run(arguments), 0, harness.standardError.text)
        }
        return (full, summary)
    }
}
