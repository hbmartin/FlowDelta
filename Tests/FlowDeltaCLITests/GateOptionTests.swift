@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

final class GateOptionTests: XCTestCase {
    func testRustBehavioralGateKeepsMacroAndTraitChangesVisible() throws {
        let pairs = [
            ("macro_rules! flag { (1) => { false }; (1,) => { true }; }", "flag!(1)", "flag!(1,)"),
            ("", "let count = 1; stringify!(count)", "let total = 1; stringify!(total)"),
            ("struct Probe(i32);", "a < b", "b > a")
        ]
        for (index, pair) in pairs.enumerated() {
            let fixture = try temporaryGitFixture()
            let declaration = index == 2 ? "fn run(a: Probe, b: Probe) -> bool" : "fn run()"
            let terminator = index == 2 ? "" : ";"
            let impl = "impl PartialEq for Probe { fn eq(&self, other: &Self) -> bool { self.0 == other.0 } }\n"
                + "impl PartialOrd for Probe { fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> { "
                + "self.0.partial_cmp(&other.0) } "
                + "fn lt(&self, other: &Self) -> bool { print!(\"lt\"); self.0 < other.0 } }\n"
            let preamble = pair.0 + "\n" + (index == 2 ? impl : "")
            try fixture.write("\(preamble)\(declaration) { \(pair.1)\(terminator) }\n", to: "src/lib.rs")
            try fixture.commit("base")
            try fixture.write("\(preamble)\(declaration) { \(pair.2)\(terminator) }\n", to: "src/lib.rs")
            try fixture.commit("target")
            let result = fixture.run(["analyze", "--noise", "hide-cosmetic", "--fail-on", "behavioral", "HEAD^"])
            XCTAssertEqual(result.status, 2, result.output)
        }
    }

    func testRustAssociatedConstantChangesTripTheAnyGate() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("pub struct Cart; impl Cart { pub const LIMIT: u8 = 10; }\n", to: "src/lib.rs")
        try fixture.commit("base")
        try fixture.write("pub struct Cart; impl Cart { pub const LIMIT: u8 = 20; }\n", to: "src/lib.rs")
        try fixture.commit("target")
        let result = fixture.run(["analyze", "--fail-on", "any", "HEAD^"])
        XCTAssertEqual(result.status, 2, result.error)
        XCTAssertTrue(result.output.contains("Cart.LIMIT"))
    }

    func testTheBehavioralGateKeepsAnOptionalCallArgumentChangeVisible() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write(
            "function f(value, target) { const total = value + 1; return target?.(total); }\n",
            to: "a.js"
        )
        try fixture.commit("base")
        try fixture.write("function f(value, target) { return target?.(value + 1); }\n", to: "a.js")
        try fixture.commit("target")
        let harness = fixture.harness()
        XCTAssertEqual(harness.run(["-C", fixture.directory.path, "--fail-on", "behavioral", "HEAD^"]), 2)
        XCTAssertEqual(harness.standardError.text, "--fail-on tripped: behavioral\n")
    }

    func testAnalysisErrorsAreReportedAfterOutputAndTakePrecedenceOverTheGate() throws {
        let saved = try savedChangeReport()
        let report = RevisionFlowDeltaReport(
            base: saved.report.base,
            target: saved.report.target,
            files: saved.report.files,
            diagnostics: [.init(severity: .error, code: .resourceLimit, message: "File is too large.", path: "A.swift")]
        )
        let path = saved.directory.appending(path: "partial.json")
        try FlowDeltaReportExporter().render(report, format: .json).write(to: path, atomically: true, encoding: .utf8)
        let harness = saved.harness()
        XCTAssertEqual(harness.run(["--report", path.path, "--format", "json", "--fail-on", "removed"]), 1)
        XCTAssertTrue(harness.standardOutput.text.contains("File is too large."))
        XCTAssertEqual(harness.standardError.text, "Analysis failed in A.swift: File is too large.\n")
    }

    func testSavedReportWithoutConcernsTripsOnControlEdgeChanges() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("function f() { log('one'); log('two'); }\n", to: "a.js")
        try fixture.commit("base")
        try fixture.write("function f() { log('two'); log('one'); }\n", to: "a.js")
        try fixture.commit("target")
        let live = fixture.harness()
        XCTAssertEqual(live.run(["-C", fixture.directory.path, "--format", "json", "HEAD^"]), 0)
        let decoded = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(live.standardOutput.text.utf8))
        let report = decoded.report
        XCTAssertTrue(report.functionDeltas.flatMap(\.nodes).allSatisfy { $0.state == .retained })
        let withoutConcerns = RevisionFlowDeltaReport(base: report.base, target: report.target, files: report.files)
        let path = fixture.directory.appending(path: "saved.json")
        try FlowDeltaReportExporter().render(withoutConcerns, format: .json)
            .write(to: path, atomically: true, encoding: .utf8)
        let saved = fixture.harness()
        XCTAssertEqual(saved.run(["--report", path.path, "--fail-on", "behavioral"]), 2)
    }

    func testParsesRepeatedConditions() throws {
        let command = try XCTUnwrap(
            FlowDeltaCommand.parseAsRoot(["--fail-on", "affected", "--fail-on", "modified", "base"]) as? AnalyzeCommand
        )
        XCTAssertEqual(command.gate.failOn, [.affected, .modified])
        let plain = try XCTUnwrap(FlowDeltaCommand.parseAsRoot(["base"]) as? AnalyzeCommand)
        XCTAssertEqual(plain.gate.failOn, [])
    }

    func testUnknownConditionsAreUsageErrors() {
        for arguments in [["--fail-on", "everything", "main"], ["--fail-on", "main"]] {
            let harness = CommandHarness()
            XCTAssertEqual(harness.run(arguments), 64, "\(arguments)")
            XCTAssertTrue(harness.standardError.text.hasPrefix("Error: "), harness.standardError.text)
            XCTAssertEqual(harness.standardOutput.text, "")
        }
    }

    func testTrippedGateExitsWith2AfterWritingEveryOutput() throws {
        let saved = try savedChangeReport()
        let everything = FlowDeltaGate(conditions: Set(FlowDeltaGate.Condition.allCases))
        let tripped = everything.evaluate(saved.report, noise: .showAll)
        XCTAssertTrue(tripped.contains(.removed) && tripped.contains(.affected), "\(tripped)")

        let markdown = saved.directory.appending(path: "report.md")
        let json = saved.directory.appending(path: "copy.json")
        let harness = saved.harness()
        let status = harness.run([
            "--report", saved.path, "--fail-on", "any", "--fail-on", "affected", "--fail-on", "removed",
            "-o", markdown.path, "--format", "markdown", "--emit", "json=\(json.path)"
        ])
        XCTAssertEqual(status, 2, harness.standardError.text)
        XCTAssertEqual(harness.standardError.text, "--fail-on tripped: removed, affected, any\n")
        let options = FlowDeltaExportOptions(listsUnchangedEntities: false)
        XCTAssertEqual(
            try String(contentsOf: markdown, encoding: .utf8),
            try FlowDeltaReportExporter().render(saved.report, format: .markdown, options: options)
        )
        XCTAssertEqual(
            try String(contentsOf: json, encoding: .utf8),
            try FlowDeltaReportExporter().render(saved.report, format: .json, options: options)
        )

        let toStandardOutput = saved.harness()
        XCTAssertEqual(toStandardOutput.run(["--report", saved.path, "--fail-on", "removed"]), 2)
        XCTAssertEqual(toStandardOutput.standardOutput.text, try saved.table())
        XCTAssertEqual(toStandardOutput.standardError.text, "--fail-on tripped: removed\n")
    }

    func testPassingGateExitsWith0() throws {
        let directory = try temporaryDirectory()
        let report = directory.appending(path: "empty.json")
        try CommandRunnerTests.emptyReportJSON.write(to: report, atomically: true, encoding: .utf8)
        let harness = CommandHarness(environment: [:], directory: directory)
        XCTAssertEqual(harness.run(["--report", report.path, "--fail-on", "any", "--fail-on", "tangled"]), 0)
        XCTAssertEqual(harness.standardError.text, "")
    }

    func testGateUsesTheExportNoisePolicy() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("function f(a) {\n  const b = a + 1;\n  return b;\n}\n", to: "a.js")
        try fixture.commit("base")
        try fixture.write("function f(a) {\n  const b = a + 1\n  return b\n}\n", to: "a.js")
        try fixture.commit("target")

        let shown = fixture.harness()
        XCTAssertEqual(shown.run(["-C", fixture.directory.path, "--fail-on", "modified", "HEAD^"]), 2)
        XCTAssertEqual(shown.standardError.text, "--fail-on tripped: modified\n")

        let hidden = fixture.harness()
        let arguments = ["-C", fixture.directory.path, "--noise", "hide-cosmetic", "--fail-on", "modified", "HEAD^"]
        XCTAssertEqual(hidden.run(arguments), 0, hidden.standardError.text)
        XCTAssertEqual(hidden.standardError.text, "")
    }

    func testGateStillDecidesWhenStandardOutputCloses() throws {
        let saved = try savedChangeReport()
        var harness = saved.harness()
        harness.context.standardOutput = CommandOutputStream { _ in throw OutputWriterError.brokenPipe }
        XCTAssertEqual(harness.run(["--report", saved.path, "--fail-on", "removed"]), 2)
        XCTAssertEqual(harness.standardError.text, "--fail-on tripped: removed\n")

        let empty = saved.directory.appending(path: "empty.json")
        try CommandRunnerTests.emptyReportJSON.write(to: empty, atomically: true, encoding: .utf8)
        var passing = saved.harness()
        passing.context.standardOutput = CommandOutputStream { _ in throw OutputWriterError.brokenPipe }
        XCTAssertEqual(passing.run(["--report", empty.path, "--fail-on", "any"]), 0)
        XCTAssertEqual(passing.standardError.text, "")
    }

    func testAReaderLeavingAnEmittedFIFOIsAWriteError() throws {
        let directory = try temporaryDirectory()
        let report = directory.appending(path: "report.json")
        let fifo = directory.appending(path: "report.fifo")
        // Larger than any pipe buffer, so the write is still going when the reader leaves.
        let padding = String(repeating: "x", count: 400_000)
        try CommandRunnerTests.emptyReportJSON
            .replacingOccurrences(of: "\"value\": \"target\"", with: "\"value\": \"\(padding)\"")
            .write(to: report, atomically: true, encoding: .utf8)
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let reader = Thread {
            let descriptor = open(fifo.path, O_RDONLY)
            if descriptor >= 0 {
                close(descriptor)
            }
        }
        reader.start()

        let harness = CommandHarness(environment: [:], directory: directory)
        let status = harness.run(["--report", report.path, "--emit", "json=\(fifo.path)", "--fail-on", "any"])
        XCTAssertEqual(status, 1, harness.standardError.text)
        XCTAssertTrue(
            harness.standardError.text.hasPrefix("Error: Could not write \(fifo.path): "),
            harness.standardError.text
        )
        XCTAssertEqual(harness.standardOutput.text, "", "Standard output comes after the failed file")
    }

    func testRuntimeErrorsStillExitWith1() throws {
        let missing = try temporaryDirectory().appending(path: "missing.json")
        let harness = CommandHarness()
        XCTAssertEqual(harness.run(["--report", missing.path, "--fail-on", "any"]), 1)
        XCTAssertFalse(harness.standardError.text.contains("--fail-on tripped"), harness.standardError.text)
    }
}
