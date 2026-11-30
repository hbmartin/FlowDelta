import ArgumentParser
@testable import FlowDeltaCommandLine
import FlowDeltaExport
import Foundation
import XCTest

final class FlowDeltaCommandTests: XCTestCase {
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
        try FlowDeltaCommand.parse([
            "-C", directory.path, "--format", "json", "--walkthrough", "--output", json.path, "HEAD^"
        ]).run(gitEnvironment: fixture.environment)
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
        try FlowDeltaCommand.parse([
            "-C", directory.path, "--format", "json", "--walkthrough", "--output", json.path, "HEAD^"
        ]).run(gitEnvironment: fixture.environment)
        let document = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(contentsOf: json))
        let nodes = try XCTUnwrap(document.report.functionDeltas.first?.newGraph?.nodes)
        let loop = try XCTUnwrap(nodes.first { $0.kind == .condition })
        XCTAssertEqual(loop.label, "loop")
        XCTAssertFalse(loop.sourceRanges.isEmpty)
        XCTAssertTrue(document.walkthrough.contains { $0.narration.contains("Adds `loop`") })
        XCTAssertTrue(FlowDeltaReportExporter().mermaid(document.report).contains("{\"loop\"}"))
    }

    func testParsesRepositoryFormatOutputAndRevisions() throws {
        let command = try FlowDeltaCommand.parse([
            "-C", "/tmp/repository",
            "--format", "markdown",
            "--output", "/tmp/report.md",
            "base", "target"
        ])

        XCTAssertEqual(command.repository, "/tmp/repository")
        XCTAssertEqual(command.format, .markdown)
        XCTAssertEqual(command.output, "/tmp/report.md")
        XCTAssertEqual(command.base, "base")
        XCTAssertEqual(command.target, "target")
    }

    func testTargetDefaultsToHead() throws {
        let command = try FlowDeltaCommand.parse(["base"])

        XCTAssertEqual(command.target, "HEAD")
        XCTAssertEqual(command.format, .table)
    }

    func testRejectsUnknownFormat() {
        XCTAssertThrowsError(try FlowDeltaCommand.parse(["--format", "xml", "base"]))
    }

    func testParsesNoiseGroupingAndWalkthroughIntoExportOptions() throws {
        let command = try FlowDeltaCommand.parse([
            "--noise",
            "hide-cosmetic",
            "--group-by-concern",
            "--walkthrough",
            "base"
        ])
        XCTAssertEqual(
            command.exportOptions,
            FlowDeltaExportOptions(noise: .hideCosmetic, groupByConcern: true, includeWalkthrough: true)
        )
        XCTAssertEqual(try FlowDeltaCommand.parse(["base"]).exportOptions, .default)
        XCTAssertThrowsError(try FlowDeltaCommand.parse(["--noise", "hide-everything", "base"]))
        XCTAssertEqual(FlowDeltaCommand.configuration.version, "0.3.5")
    }

    func testHelpShowsTheNoiseDefaultAsTheSpellingTheParserAccepts() throws {
        let help = FlowDeltaCommand.helpMessage(columns: 1000)
        XCTAssertTrue(help.contains("(default: show-all)"), help)
        XCTAssertEqual(try FlowDeltaCommand.parse(["--noise", "show-all", "base"]).exportOptions, .default)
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
        let command = try FlowDeltaCommand.parse([
            "-C", fixture.directory.path, "--format", "json", "--output", output.path,
            "--noise", "hide-cosmetic", "--group-by-concern", "--walkthrough", "HEAD^"
        ])
        try command.run(gitEnvironment: fixture.environment)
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
}

private struct GitFixture {
    let directory: URL
    let environment: [String: String]

    init(_ directory: URL, inheriting inherited: [String: String] = ProcessInfo.processInfo.environment) throws {
        self.directory = directory
        var environment = inherited.filter { $0.key == "PATH" || $0.key == "TMPDIR" }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        self.environment = environment
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try git("init", "-q", "--template=")
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = directory
        process.environment = environment
        process.arguments = [
            "-c", "user.name=FlowDelta", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
            "-c", "core.hooksPath=/dev/null"
        ] + arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(bytes: data, encoding: .utf8) ?? "Git returned non-UTF-8 output"
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "GitFixture",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(message)"]
            )
        }
        return message
    }
}
