import ArgumentParser
@testable import FlowDeltaCommandLine
import FlowDeltaExport
import Foundation
import XCTest

final class FlowDeltaCommandTests: XCTestCase {
    func testARefusedDeepStackWorkerExitsWithAnError() {
        let harness = CommandHarness()
        let status = CommandRunner(context: harness.context).run(
            ["analyze", "HEAD"],
            startDeepThread: { _, _ in false }
        )

        XCTAssertEqual(status, 1)
        XCTAssertEqual(harness.standardOutput.text, "")
        XCTAssertTrue(harness.standardError.text.contains("Could not start a FlowDelta analysis worker"))
    }

    func testGitDiffDoesNotBindASwiftExtensionToAnotherModulesNominal() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString,
            directoryHint: .isDirectory
        )
        let fixture = try GitFixture(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = [
            "ModuleA/Box.swift": "struct Box<Item> { var value: Int }",
            "ModuleB/Box.swift": "struct Box {}",
            "ModuleB/Item.swift": "struct Item { var value: Int }",
            "ModuleB/Use.swift": "extension Box { func render() -> Int { let value: Item? = nil; return 1 } }"
        ]
        for (path, text) in before {
            let source = directory.appending(path: path)
            try FileManager.default.createDirectory(
                at: source.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try text.write(to: source, atomically: true, encoding: .utf8)
        }
        try fixture.git("add", "ModuleA", "ModuleB")
        try fixture.git("commit", "-qm", "base")
        for (path, text) in before where path != "ModuleB/Box.swift" {
            let after = text.replacingOccurrences(of: "value: Int", with: "value: Int64")
                .replacingOccurrences(of: "return 1", with: "return 2")
            try after.write(to: directory.appending(path: path), atomically: true, encoding: .utf8)
        }
        try fixture.git("commit", "-qam", "target")
        let json = directory.appending(path: "report.json")
        let harness = fixture.harness()
        XCTAssertEqual(
            harness.run(["-C", directory.path, "--format", "json", "--walkthrough", "--output", json.path, "HEAD^"]),
            0,
            harness.standardError.text
        )
        let document = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(contentsOf: json))
        let report = document.report
        XCTAssertEqual(report.files.map(\.path), ["ModuleA/Box.swift", "ModuleB/Item.swift", "ModuleB/Use.swift"])
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.entityID)
        let item = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "Item" }?.entityID)
        XCTAssertTrue(try XCTUnwrap(report.concerns).flatMap(\.links).contains {
            $0.from == render && $0.to == item && $0.reason == .reference
        })
    }

    func testBareGoLoopKeepsItsLabelInGraphAndWalkthroughExports() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString,
            directoryHint: .isDirectory
        )
        let fixture = try GitFixture(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "pump.go")
        try "package p\nfunc pump() { work(0) }\n".write(to: source, atomically: true, encoding: .utf8)
        try fixture.git("add", "pump.go")
        try fixture.git("commit", "-qm", "base")
        try "package p\nfunc pump() { work(0); for { work(1) } }\n".write(to: source, atomically: true, encoding: .utf8)
        try fixture.git("commit", "-qam", "target")

        let json = directory.appending(path: "report.json")
        let harness = fixture.harness()
        XCTAssertEqual(
            harness.run(["-C", directory.path, "--format", "json", "--walkthrough", "--output", json.path, "HEAD^"]),
            0,
            harness.standardError.text
        )
        let document = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(contentsOf: json))
        let nodes = try XCTUnwrap(document.report.functionDeltas.first?.newGraph?.nodes)
        let loop = try XCTUnwrap(nodes.first { $0.kind == .condition })
        XCTAssertEqual(loop.label, "loop")
        XCTAssertFalse(loop.sourceRanges.isEmpty)
        XCTAssertTrue(document.walkthrough.contains { $0.narration.contains("Adds `loop`") })
        XCTAssertTrue(FlowDeltaReportExporter().mermaid(document.report).contains("{\"loop\"}"))
    }

    func testParsesRepositoryFormatOutputAndRevisions() throws {
        let command = try analyze([
            "-C", "/tmp/repository",
            "--format", "markdown",
            "--output", "/tmp/report.md",
            "base", "target"
        ])

        XCTAssertEqual(command.repository.repository, "/tmp/repository")
        XCTAssertEqual(command.output.format, .markdown)
        XCTAssertEqual(command.output.output, "/tmp/report.md")
        XCTAssertEqual(try command.revisions.spec(), .commits("base", "target"))
    }

    func testTargetDefaultsToHead() throws {
        let command = try analyze(["base"])

        XCTAssertEqual(try command.revisions.spec(), .commits("base", "HEAD"))
        XCTAssertEqual(command.output.format, .table)
    }

    func testRejectsUnknownFormat() {
        XCTAssertThrowsError(try analyze(["--format", "xml", "base"]))
    }

    func testParsesNoiseGroupingAndWalkthroughIntoExportOptions() throws {
        let command = try analyze([
            "--noise",
            "hide-cosmetic",
            "--group-by-concern",
            "--walkthrough",
            "base"
        ])
        XCTAssertEqual(
            command.output.exportOptions,
            FlowDeltaExportOptions(
                noise: .hideCosmetic,
                groupByConcern: true,
                includeWalkthrough: true,
                listsUnchangedEntities: false
            )
        )
        // The command line hides unchanged rows unless --show-unchanged restores the library default.
        XCTAssertEqual(
            try analyze(["base"]).output.exportOptions,
            FlowDeltaExportOptions(listsUnchangedEntities: false)
        )
        XCTAssertEqual(try analyze(["--show-unchanged", "base"]).output.exportOptions, .default)
        XCTAssertThrowsError(try analyze(["--noise", "hide-everything", "base"]))
        XCTAssertEqual(FlowDeltaCommand.configuration.version, "0.4.0")
    }

    func testHelpShowsTheNoiseDefaultAsTheSpellingTheParserAccepts() throws {
        let help = FlowDeltaCommand.helpMessage(for: AnalyzeCommand.self, columns: 1000)
        // ArgumentParser 0.x prints "(default: show-all)" and 1.x "(values: …; default: show-all)".
        XCTAssertTrue(help.contains("default: show-all)"), help)
        XCTAssertEqual(
            try analyze(["--noise", "show-all", "--show-unchanged", "base"]).output.exportOptions,
            .default
        )
    }

    func testHideCosmeticKeepsBehavioralPunctuationInTheExport() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString,
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let unrelated = try GitFixture(directory.appending(path: "unrelated", directoryHint: .isDirectory))
        let unrelatedSource = unrelated.directory.appending(path: "unrelated.js")
        try "function other() { return 1; }".write(to: unrelatedSource, atomically: true, encoding: .utf8)
        try unrelated.git("add", "unrelated.js")
        try unrelated.git("commit", "-qm", "unrelated")
        try "function other() { return 2; }".write(to: unrelatedSource, atomically: true, encoding: .utf8)
        try unrelated.git("add", "unrelated.js")
        let unrelatedHead = try unrelated.git("rev-parse", "HEAD")
        let unrelatedIndex = try unrelated.git("ls-files", "--stage")

        var inherited = ProcessInfo.processInfo.environment
        inherited["GIT_DIR"] = unrelated.directory.appending(path: ".git").path
        inherited["GIT_WORK_TREE"] = unrelated.directory.path
        inherited["GIT_INDEX_FILE"] = unrelated.directory.appending(path: ".git/index").path
        let fixture = try GitFixture(
            directory.appending(path: "fixture", directoryHint: .isDirectory),
            inheriting: inherited
        )
        let source = fixture.directory.appending(path: "view.jsx")
        try """
        function View() { return <p>;</p>; }
        function make(a,b,c) { return () => { a; (b)(c); }; }
        function order() { first(); second(); finish(); cleanup(); }
        """.write(to: source, atomically: true, encoding: .utf8)
        try fixture.git("add", "view.jsx")
        try fixture.git("commit", "-qm", "base")
        try """
        function View() { return <p></p>; }
        function make(a,b,c) { return () => { a(b); (c); }; }
        function order() { second(); first()
        finish(); cleanup() }
        """.write(to: source, atomically: true, encoding: .utf8)
        try fixture.git("commit", "-qam", "target")

        let output = directory.appending(path: "report.json")
        let harness = fixture.harness()
        let status = harness.run([
            "-C", fixture.directory.path, "--format", "json", "--output", output.path,
            "--noise", "hide-cosmetic", "--group-by-concern", "--walkthrough", "HEAD^"
        ])
        XCTAssertEqual(status, 0, harness.standardError.text)
        let document = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(contentsOf: output))
        XCTAssertEqual(document.report.files.map(\.path), ["view.jsx"])
        XCTAssertEqual(document.report.concerns?.map(\.kind), [.behavioral, .behavioral, .behavioral])
        let punctuation = document.report.functionDeltas.filter { $0.entityChange.new?.name != "order" }
        XCTAssertEqual(punctuation.count, 2)
        XCTAssertTrue(punctuation.allSatisfy { function in
            function.nodes.contains { $0.state == .modified && $0.noise == nil }
        })
        XCTAssertEqual(document.walkthrough.count, 3)
        XCTAssertTrue(document.walkthrough.contains { $0.narration.contains("a(b); (c)") })
        let reorder = document.walkthrough.filter { $0.functionName.hasPrefix("order") }
        XCTAssertEqual(reorder.map(\.kind), [.controlFlow])
        XCTAssertEqual(reorder.first?.narration, "Reorders `first()`.")
        XCTAssertEqual(try unrelated.git("rev-parse", "HEAD"), unrelatedHead)
        XCTAssertEqual(try unrelated.git("ls-files", "--stage"), unrelatedIndex)
    }

    /// Parses `arguments` as the root command does and returns the `analyze` command it selects.
    private func analyze(_ arguments: [String]) throws -> AnalyzeCommand {
        let command = try FlowDeltaCommand.parseAsRoot(arguments)
        return try XCTUnwrap(command as? AnalyzeCommand)
    }
}
