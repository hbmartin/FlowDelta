import ArgumentParser
@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class CommandRunnerTests: XCTestCase {
    func testVersionFlagPrintsTheCurrentVersion() {
        XCTAssertEqual(FlowDeltaVersion.current, "0.4.0-dev")
        for arguments in [["--version"], ["analyze", "--version"]] {
            let harness = CommandHarness()
            XCTAssertEqual(harness.run(arguments), 0, "\(arguments)")
            XCTAssertEqual(harness.standardOutput.text, "0.4.0-dev\n")
            XCTAssertEqual(harness.standardError.text, "")
        }
    }

    func testHelpListsAnalyzeButNotThePendingSubcommands() {
        let harness = CommandHarness()
        XCTAssertEqual(harness.run(["--help"]), 0)
        let help = harness.standardOutput.text
        XCTAssertTrue(help.contains("analyze"), help)
        for name in ["explain", "interdiff", "paths", "stack", "conflicts"] {
            XCTAssertFalse(help.contains(name), "\(name) should be hidden:\n\(help)")
        }
        let analyzeHelp = CommandHarness()
        XCTAssertEqual(analyzeHelp.run(["analyze", "--help"]), 0)
        for option in ["--repository", "--format", "--output", "--emit", "--report", "--staged", "--worktree"] {
            XCTAssertTrue(analyzeHelp.standardOutput.text.contains(option), option)
        }
    }

    func testAnalyzeIsTheDefaultSubcommand() throws {
        XCTAssertTrue(try FlowDeltaCommand.parseAsRoot(["main"]) is AnalyzeCommand)
        XCTAssertTrue(try FlowDeltaCommand.parseAsRoot(["-C", "/tmp", "main"]) is AnalyzeCommand)
        XCTAssertTrue(try FlowDeltaCommand.parseAsRoot(["analyze", "main"]) is AnalyzeCommand)
        XCTAssertTrue(try FlowDeltaCommand.parseAsRoot(["paths"]) is PathsCommand)
        let named = try XCTUnwrap(FlowDeltaCommand.parseAsRoot(["analyze", "paths"]) as? AnalyzeCommand)
        XCTAssertEqual(try named.revisions.spec(), .commits("paths", "HEAD"))
    }

    func testPendingSubcommandsAreUnavailableUsageErrors() {
        for name in ["explain", "interdiff", "paths", "stack", "conflicts"] {
            let harness = CommandHarness()
            XCTAssertEqual(harness.run([name, "main"]), 64, name)
            XCTAssertEqual(
                harness.standardError.text,
                "flowdelta \(name) is not yet available. To analyze a revision named `\(name)`, "
                    + "run `flowdelta analyze \(name) …`.\n"
            )
            XCTAssertEqual(harness.standardOutput.text, "")
        }
    }

    func testUsageErrorsExitWith64() {
        let invalid: [[String]] = [
            ["--format", "xml", "main"],
            ["--noise", "hide-everything", "main"],
            ["--emit", "xml=report.xml", "main"],
            ["--emit", "json", "main"],
            ["--emit", "json=", "main"],
            ["--emit", "json=report.out", "--emit", "markdown=report.out", "main"],
            ["--output", "report.out", "--emit", "markdown=./report.out", "main"],
            ["--report", "report.json", "main"],
            ["--report", "report.json", "--staged"],
            ["--unknown-option", "main"]
        ]
        for arguments in invalid {
            let harness = CommandHarness()
            XCTAssertEqual(harness.run(arguments), 64, "\(arguments)")
            XCTAssertTrue(
                harness.standardError.text.hasPrefix("Error: "),
                "\(arguments): \(harness.standardError.text)"
            )
            XCTAssertEqual(harness.standardOutput.text, "")
        }
    }

    func testRuntimeErrorsExitWith1() throws {
        let missing = try temporaryDirectory().appending(path: "missing", directoryHint: .isDirectory)
        let harness = CommandHarness()
        XCTAssertEqual(harness.run(["-C", missing.path, "HEAD^"]), 1)
        XCTAssertEqual(harness.standardError.text, "Error: Git repository not found at \(missing.path).\n")
        XCTAssertEqual(harness.standardOutput.text, "")
    }

    func testBlockingBridgeReturnsAsyncResultsAndErrors() throws {
        XCTAssertEqual(try CommandRunner.wait { await Task.yield(); return 42 }, 42)
        XCTAssertThrowsError(try CommandRunner.wait { () async throws -> Int in throw CancellationError() }) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testClosedStandardOutputEndsTheRunCleanly() throws {
        let directory = try temporaryDirectory()
        let report = directory.appending(path: "report.json")
        try Self.emptyReportJSON.write(to: report, atomically: true, encoding: .utf8)
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        defer { try? pipe.fileHandleForWriting.close() }
        var harness = CommandHarness(directory: directory)
        harness.context.standardOutput = .fileDescriptor(pipe.fileHandleForWriting.fileDescriptor)

        XCTAssertEqual(harness.run(["--report", report.path]), 0)
        XCTAssertEqual(harness.run(["--version"]), 0)
        XCTAssertEqual(harness.standardError.text, "")
    }

    func testFileDescriptorWriterReportsABrokenPipe() throws {
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        defer { try? pipe.fileHandleForWriting.close() }
        let stream = CommandOutputStream.fileDescriptor(pipe.fileHandleForWriting.fileDescriptor)
        XCTAssertThrowsError(try stream.write("table\n")) { error in
            XCTAssertEqual(error as? OutputWriterError, .brokenPipe)
        }
    }

    func testFileDescriptorWriterWritesEveryByte() async throws {
        let pipe = Pipe()
        let text = String(repeating: "flow delta\n", count: 20000)
        let reader = Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }
        try CommandOutputStream.fileDescriptor(pipe.fileHandleForWriting.fileDescriptor).write(text)
        try pipe.fileHandleForWriting.close()
        let data = await reader.value
        XCTAssertEqual(String(bytes: data, encoding: .utf8), text)
    }

    func testUnreadableReportsAreErrors() throws {
        let directory = try temporaryDirectory()
        let missing = CommandHarness(directory: directory)
        XCTAssertEqual(missing.run(["--report", "missing.json"]), 1)
        XCTAssertTrue(missing.standardError.text.hasPrefix("Error: Could not read the report missing.json: "))

        try "{\"files\": []}".write(to: directory.appending(path: "bad.json"), atomically: true, encoding: .utf8)
        let invalid = CommandHarness(directory: directory)
        XCTAssertEqual(invalid.run(["--report", "bad.json"]), 1)
        XCTAssertTrue(
            invalid.standardError.text.hasPrefix("Error: bad.json is not a FlowDelta JSON report: "),
            invalid.standardError.text
        )
        XCTAssertTrue(invalid.standardError.text.contains("base"), invalid.standardError.text)
    }

    func testArgumentParserRunUsesThisProcessContext() throws {
        let directory = try temporaryDirectory()
        let report = directory.appending(path: "report.json")
        let markdown = directory.appending(path: "report.md")
        try Self.emptyReportJSON.write(to: report, atomically: true, encoding: .utf8)

        var command = try FlowDeltaCommand.parseAsRoot([
            "--report", report.path, "--format", "markdown", "--output", markdown.path
        ])
        try command.run()

        let empty = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(Self.emptyReportJSON.utf8))
        XCTAssertEqual(
            try String(contentsOf: markdown, encoding: .utf8),
            try FlowDeltaReportExporter().render(empty.report, format: .markdown)
        )
    }

    /// A report without files, in the bare JSON shape.
    static let emptyReportJSON = """
    {"base": {"value": "base"}, "diagnostics": [], "files": [], "schemaVersion": 1, "target": {"value": "target"}}
    """
}
