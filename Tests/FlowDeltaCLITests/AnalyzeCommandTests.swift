@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class AnalyzeCommandTests: XCTestCase {
    func testRangesCompareTheirSidesOrTheMergeBase() throws {
        let fixture = try divergedFixture()
        let start = try fixture.objectID("start")
        let mainline = try fixture.objectID("mainline")
        let side = try fixture.objectID("side")

        let twoDot = try analyze(fixture, ["mainline..side"])
        XCTAssertEqual([twoDot.base.value, twoDot.target.value], [mainline, side])
        XCTAssertEqual(twoDot.files.map(\.path), ["Main.swift", "Side.swift"])

        let threeDot = try analyze(fixture, ["analyze", "mainline...side"])
        XCTAssertEqual([threeDot.base.value, threeDot.target.value], [start, side])
        XCTAssertEqual(threeDot.files.map(\.path), ["Side.swift"])

        let openEnded = try analyze(fixture, ["start.."])
        XCTAssertEqual([openEnded.base.value, openEnded.target.value], [start, side])

        let positional = try analyze(fixture, ["analyze", "mainline", "side"])
        XCTAssertEqual(positional, twoDot)
    }

    func testWorkingStateFlagsCompareTheIndexAndTheWorkingTree() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("func value() -> Int { 1 }\n", to: "Value.swift")
        try fixture.commit("base")
        let head = try fixture.objectID("HEAD")
        try fixture.write("func value() -> Int { 2 }\n", to: "Value.swift")
        try fixture.git("add", "Value.swift")
        try fixture.write("func value() -> Int { 3 }\n", to: "Value.swift")
        try fixture.write("func extra() -> Int { 4 }\n", to: "Extra.swift")

        let staged = try analyze(fixture, ["--staged"])
        XCTAssertEqual([staged.base.value, staged.target.value], [head, "INDEX"])
        XCTAssertEqual(staged.files.map(\.path), ["Value.swift"])

        let unstaged = try analyze(fixture, ["--unstaged"])
        XCTAssertEqual([unstaged.base.value, unstaged.target.value], ["INDEX", "WORKTREE"])
        XCTAssertEqual(unstaged.files.map(\.path), ["Value.swift"])

        let worktree = try analyze(fixture, ["--worktree", "HEAD"])
        XCTAssertEqual([worktree.base.value, worktree.target.value], [head, "WORKTREE"])
        XCTAssertEqual(worktree.files.map(\.path), ["Extra.swift", "Value.swift"])
        XCTAssertEqual(worktree, try analyze(fixture, ["analyze", "--worktree"]))
    }

    /// Git quotes `界.swift` as `"a/\347\225\214.swift"` by default, and its patch reads as the file's.
    func testAFileWithACJKNameIsAnalyzed() throws {
        let fixture = try temporaryGitFixture()
        let path = "\u{754C}.swift"
        try fixture.write("func value() -> Int {\n    1\n}\n", to: path)
        try fixture.commit("base")
        try fixture.write("func value() -> Int {\n    2\n}\n", to: path)
        try fixture.commit("target")

        let report = try analyze(fixture, ["HEAD~1"])
        XCTAssertEqual(report.files.map(\.path), [path])
        XCTAssertEqual(report.files.first?.functionDeltas.compactMap(\.entityChange.new?.name), ["value"])
    }

    func testARevisionNamedLikeASubcommandRunsThroughAnalyze() throws {
        let fixture = try divergedFixture()
        try fixture.git("tag", "paths", "start")

        let report = try analyze(fixture, ["analyze", "paths"])
        XCTAssertEqual(report.base.value, try fixture.objectID("start"))
        XCTAssertEqual(report.target.value, try fixture.objectID("side"))

        let harness = fixture.harness()
        XCTAssertEqual(harness.run(["paths"]), 64)
    }

    func testEmitWritesSeveralFormatsFromOneAnalysis() throws {
        let fixture = try divergedFixture()
        let output = try temporaryDirectory()
        let harness = fixture.harness()
        let status = harness.run([
            "-C", fixture.directory.path, "--emit", "json=\(output.path)/report.json",
            "--emit", "markdown=\(output.path)/report.md", "--group-by-concern", "mainline..side"
        ])
        XCTAssertEqual(status, 0, harness.standardError.text)

        let data = try Data(contentsOf: output.appending(path: "report.json"))
        let report = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: data).report
        XCTAssertEqual(report.files.map(\.path), ["Main.swift", "Side.swift"])
        let options = FlowDeltaExportOptions(groupByConcern: true)
        let exporter = FlowDeltaReportExporter()
        XCTAssertEqual(
            try String(contentsOf: output.appending(path: "report.md"), encoding: .utf8),
            try exporter.render(report, format: .markdown, options: options)
        )
        XCTAssertEqual(harness.standardOutput.text, try exporter.render(report, format: .table, options: options))
        XCTAssertEqual(
            String(bytes: data, encoding: .utf8),
            try exporter.render(report, format: .json, options: options)
        )
    }

    func testOutputPathsResolveInTheCurrentDirectory() throws {
        let fixture = try divergedFixture()
        let arguments = ["-o", "out/report.md", "--format", "markdown", "--emit", "json=report.json", "mainline..side"]
        let harness = fixture.harness()
        XCTAssertEqual(harness.run(arguments), 1)
        XCTAssertTrue(harness.standardError.text.hasPrefix("Error: Could not write out/report.md: "))
        try FileManager.default.createDirectory(
            at: fixture.directory.appending(path: "out", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        let retry = fixture.harness()
        XCTAssertEqual(retry.run(arguments), 0, retry.standardError.text)
        XCTAssertEqual(retry.standardOutput.text, "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appending(path: "out/report.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appending(path: "report.json").path))
    }

    func testReportReadsEitherJSONShapeWithoutGit() throws {
        let fixture = try divergedFixture()
        let output = try temporaryDirectory()
        let bare = output.appending(path: "bare.json")
        let walkthrough = output.appending(path: "walkthrough.json")
        let markdown = output.appending(path: "direct.md")
        let harness = fixture.harness()
        for arguments in [
            ["--format", "json", "-o", bare.path],
            ["--format", "json", "--walkthrough", "-o", walkthrough.path],
            ["--format", "markdown", "--walkthrough", "-o", markdown.path]
        ] {
            XCTAssertEqual(harness.run(arguments + ["mainline..side"]), 0, harness.standardError.text)
        }
        let direct = try String(contentsOf: markdown, encoding: .utf8)

        let missingRepository = output.appending(path: "no-repository", directoryHint: .isDirectory).path
        for saved in [bare, walkthrough] {
            let replay = CommandHarness(environment: [:], directory: output)
            let status = replay.run([
                "-C", missingRepository, "--report", saved.lastPathComponent, "--format", "markdown", "--walkthrough"
            ])
            XCTAssertEqual(status, 0, replay.standardError.text)
            XCTAssertEqual(replay.standardOutput.text, direct, saved.lastPathComponent)
        }

        let roundTrip = CommandHarness(environment: [:], directory: output)
        XCTAssertEqual(roundTrip.run(["--report", walkthrough.path, "--format", "json", "--walkthrough"]), 0)
        XCTAssertEqual(roundTrip.standardOutput.text, try String(contentsOf: walkthrough, encoding: .utf8))
    }

    /// Three commits: `start`, then `mainline` changing Main.swift, and `side` (checked out) adding Side.swift to
    /// `start`.
    private func divergedFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write("func main() -> Int { 1 }\n", to: "Main.swift")
        try fixture.commit("start")
        try fixture.git("tag", "start")
        try fixture.write("func main() -> Int { 2 }\n", to: "Main.swift")
        try fixture.commit("mainline")
        try fixture.git("tag", "mainline")
        try fixture.git("checkout", "-q", "-b", "side", "start")
        try fixture.write("func side() -> Int { 3 }\n", to: "Side.swift")
        try fixture.commit("side")
        return fixture
    }

    /// Runs `flowdelta` in the fixture with JSON output and returns the report it wrote.
    private func analyze(_ fixture: GitFixture, _ arguments: [String]) throws -> RevisionFlowDeltaReport {
        let harness = fixture.harness()
        let status = harness.run(arguments + ["--format", "json"])
        XCTAssertEqual(status, 0, "\(arguments): \(harness.standardError.text)")
        let data = Data(harness.standardOutput.text.utf8)
        return try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: data).report
    }
}
