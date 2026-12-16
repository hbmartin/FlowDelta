@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class FormatOptionTests: XCTestCase {
    /// The options the command line renders non-table formats with by default.
    private let options = FlowDeltaExportOptions(listsUnchangedEntities: false)

    func testChangedHeaderAndBodyBothAppearInRangesAndCodeQL() throws {
        let fixture = try temporaryGitFixture()
        let path = "Calculate.swift"
        try fixture.write("func calculate(value: Int = 0) -> Int {\n    return value + 1\n}\n", to: path)
        try fixture.commit("base")
        try fixture.write("func calculate(value: Int = 2) -> Int {\n    return value + 3\n}\n", to: path)
        try fixture.commit("target")

        let ranges = fixture.harness()
        let revisions = ["-C", fixture.directory.path, "HEAD^", "--range-scope", "changed"]
        XCTAssertEqual(ranges.run(revisions + ["--format", "ranges"]), 0, ranges.standardError.text)
        let report = try JSONDecoder().decode(AffectedRanges.self, from: Data(ranges.standardOutput.text.utf8))
        XCTAssertEqual(report.files, [.init(path: path, ranges: [.init(1, 2)])])

        let codeql = fixture.harness()
        XCTAssertEqual(codeql.run(revisions + ["--format", "codeql-ranges"]), 0, codeql.standardError.text)
        XCTAssertTrue(codeql.standardOutput.text.contains("Calculate.swift\", 1, 2]"))
    }

    func testSARIFFormatIsAValidLogNamingThisVersion() throws {
        let saved = try savedChangeReport()
        let harness = saved.harness()
        XCTAssertEqual(harness.run(["--report", saved.path, "--format", "sarif"]), 0, harness.standardError.text)
        let text = harness.standardOutput.text
        XCTAssertEqual(text, try SARIFExporter(toolVersion: FlowDeltaVersion.current).render(saved.report))

        let log = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(log["version"] as? String, "2.1.0")
        let runs = try XCTUnwrap(log["runs"] as? [[String: Any]])
        XCTAssertEqual(runs.count, 1)
        let driver = try XCTUnwrap((runs[0]["tool"] as? [String: Any])?["driver"] as? [String: Any])
        XCTAssertEqual(driver["name"] as? String, "FlowDelta")
        XCTAssertEqual(driver["version"] as? String, FlowDeltaVersion.current)
        let results = try XCTUnwrap(runs[0]["results"] as? [[String: Any]])
        XCTAssertFalse(results.isEmpty)
        for result in results {
            XCTAssertNotNil((result["message"] as? [String: Any])?["text"] as? String)
            XCTAssertNotNil(result["ruleId"] as? String)
            XCTAssertFalse((result["locations"] as? [Any])?.isEmpty ?? true)
        }
    }

    func testRangesListEveryPathTheRevisionAddedModifiedOrRenamedTo() throws {
        let repository = try ChangeRepository(test: self)
        let report = try analyzedReport(repository)
        let others = ["README.md", "assets/new.json", "config/new.yml"]
        for (arguments, scope) in [([String](), AffectedRangeScope.impact), (["--range-scope", "changed"], .changed)] {
            let harness = repository.fixture.harness()
            let status = harness.run(["-C", repository.path, "--format", "ranges"] + arguments + ["base"])
            XCTAssertEqual(status, 0, harness.standardError.text)
            let expected = AffectedRanges(report: report, scope: scope, additionalChangedPaths: others)
            XCTAssertEqual(harness.standardOutput.text, try expected.json())
            let ranges = try JSONDecoder().decode(AffectedRanges.self, from: Data(harness.standardOutput.text.utf8))
            XCTAssertEqual(ranges.scope, scope)
            let paths = ranges.files.map(\.path)
            XCTAssertTrue(Set(others).isSubset(of: paths), "\(paths)")
            XCTAssertFalse(paths.contains("notes.txt") || paths.contains("config/old.yml"), "\(paths)")
        }
    }

    /// Git heads the hunk of line 2 with line 1, whose comment holds a form feed. The heading is opaque text, so the
    /// range is the changed line rather than the whole file.
    func testRangesOfAHunkWhoseHeadingHoldsAFormFeedNameItsLine() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("value = 1  # note\u{0C}more\nx = 1\n", to: "a.py")
        try fixture.commit("base")
        try fixture.write("value = 1  # note\u{0C}more\nx = 2\n", to: "a.py")
        try fixture.commit("target")

        let result = fixture.run(["--format", "ranges", "--range-scope", "changed", "HEAD~1"])
        XCTAssertEqual(result.status, 0, result.error)
        let ranges = try decode(AffectedRanges.self, from: result.output)
        XCTAssertEqual(ranges.files, [AffectedRanges.File(path: "a.py", ranges: [AffectedRanges.LineRange(2, 2)])])
    }

    func testRangesListUntrackedFilesOfTheWorkingTree() throws {
        let repository = try ChangeRepository(test: self)
        try repository.fixture.write("draft\n", to: "drafts/idea.txt")
        try repository.fixture.write("ignored/\n", to: ".gitignore")
        try repository.fixture.write("skip\n", to: "ignored/skip.txt")
        let harness = repository.fixture.harness()
        XCTAssertEqual(harness.run(["-C", repository.path, "--format", "ranges", "--worktree", "base"]), 0)
        let ranges = try JSONDecoder().decode(AffectedRanges.self, from: Data(harness.standardOutput.text.utf8))
        let paths = ranges.files.map(\.path)
        XCTAssertTrue(paths.contains("drafts/idea.txt") && paths.contains(".gitignore"), "\(paths)")
        XCTAssertFalse(paths.contains("ignored/skip.txt"), "\(paths)")
    }

    func testCodeQLRangesJoinPathsToTheSourceRoot() throws {
        let repository = try ChangeRepository(test: self)
        let report = try analyzedReport(repository)
        let others = ["README.md", "assets/new.json", "config/new.yml"]
        let topLevel = try repository.fixture.git("rev-parse", "--show-toplevel")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let harness = repository.fixture.harness()
        let relative = harness.context.fileURL("checkout", isDirectory: true).path
        for (arguments, root) in [
            ([String](), topLevel),
            (["--ranges-root", "/work/repo"], "/work/repo"),
            (["--ranges-root", "checkout"], relative)
        ] {
            let harness = repository.fixture.harness()
            let status = harness.run(["-C", repository.path, "--format", "codeql-ranges"] + arguments + ["base"])
            XCTAssertEqual(status, 0, harness.standardError.text)
            let expected = try CodeQLExtensionExporter(sourceRoot: root)
                .render(report, scope: .impact, additionalChangedPaths: others)
            XCTAssertEqual(harness.standardOutput.text, expected, "\(arguments)")
        }
    }

    func testCodeQLRangesFromASavedReportNeedARoot() throws {
        let saved = try savedChangeReport()
        let missing = saved.harness()
        XCTAssertEqual(missing.run(["--report", saved.path, "--format", "codeql-ranges"]), 64)
        XCTAssertTrue(missing.standardError.text.contains("--ranges-root"), missing.standardError.text)

        let given = saved.harness()
        let status = given.run(["--report", saved.path, "--emit", "codeql-ranges=ranges.yml", "--ranges-root", "/src"])
        XCTAssertEqual(status, 0, given.standardError.text)
        XCTAssertEqual(
            try String(contentsOf: saved.directory.appending(path: "ranges.yml"), encoding: .utf8),
            try CodeQLExtensionExporter(sourceRoot: "/src").render(saved.report, scope: .impact)
        )
    }

    func testRangesOfASavedReportListChangedPathsFromTheRepository() throws {
        let repository = try ChangeRepository(test: self)
        let directory = try temporaryDirectory()
        let saved = directory.appending(path: "report.json")
        let save = repository.fixture.harness()
        XCTAssertEqual(save.run(["-C", repository.path, "--format", "json", "-o", saved.path, "base"]), 0)
        let report = try analyzedReport(repository)
        let others = ["README.md", "assets/new.json", "config/new.yml"]
        let expected = try AffectedRanges(report: report, scope: .impact, additionalChangedPaths: others).json()

        let inside = repository.fixture.harness()
        XCTAssertEqual(inside.run(["--report", saved.path, "--format", "ranges"]), 0, inside.standardError.text)
        XCTAssertEqual(inside.standardOutput.text, expected)
        XCTAssertEqual(inside.standardError.text, "")

        let elsewhere = CommandHarness(environment: repository.fixture.environment, directory: directory)
        let arguments = ["-C", repository.path, "--report", saved.path, "--format", "ranges"]
        XCTAssertEqual(elsewhere.run(arguments), 0, elsewhere.standardError.text)
        XCTAssertEqual(elsewhere.standardOutput.text, expected)
        XCTAssertEqual(elsewhere.standardError.text, "")
    }

    func testRangesOfASavedReportWarnWhenGitCannotListChangedPaths() throws {
        let saved = try savedChangeReport()
        let outside = saved.harness()
        XCTAssertEqual(outside.run(["--report", saved.path, "--format", "ranges"]), 0, outside.standardError.text)
        XCTAssertEqual(outside.standardOutput.text, try AffectedRanges(report: saved.report, scope: .impact).json())
        Self.assertOneWarning(outside.standardError.text, mentioning: "git could not list")

        let fixture = try temporaryGitFixture()
        try fixture.write("a\n", to: "a.txt")
        try fixture.commit("base")
        let worktree = saved.directory.appending(path: "worktree.json")
        try Self.report(base: fixture.objectID("HEAD"), target: "WORKTREE")
            .write(to: worktree, atomically: true, encoding: .utf8)
        let working = fixture.harness()
        XCTAssertEqual(working.run(["--report", worktree.path, "--format", "ranges"]), 0, working.standardError.text)
        Self.assertOneWarning(working.standardError.text, mentioning: "the index or the working tree")
    }

    func testChangedPathsReadRevisionsThatLookLikeOptionsAsRevisions() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("a\n", to: "a.txt")
        try fixture.commit("base")
        try fixture.write("b\n", to: "a.txt")
        try fixture.commit("target")
        let directory = try temporaryDirectory()
        let injected = directory.appending(path: "injected.txt")
        let crafted = directory.appending(path: "crafted.json")
        try Self.report(base: "--output=\(injected.path)", target: fixture.objectID("HEAD"))
            .write(to: crafted, atomically: true, encoding: .utf8)
        let harness = fixture.harness()
        XCTAssertEqual(harness.run(["--report", crafted.path, "--format", "ranges"]), 0, harness.standardError.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: injected.path), "git took the revision as an option")
        Self.assertOneWarning(harness.standardError.text, mentioning: "git could not list")
    }

    func testCodeQLRangesOfABareRepositoryNeedARootBeforeAnalysis() throws {
        let repository = try ChangeRepository(test: self)
        let bare = try temporaryDirectory().appending(path: "bare.git", directoryHint: .isDirectory)
        try repository.fixture.git("clone", "-q", "--bare", repository.path, bare.path)
        let loads = RecordedValues()
        var harness = repository.fixture.harness()
        let makeProvider = harness.context.makeRevisionProvider
        harness.context.makeRevisionProvider = { environment in
            loads.append(1)
            return makeProvider(environment)
        }
        XCTAssertEqual(harness.run(["-C", bare.path, "--format", "codeql-ranges", "base"]), 64)
        XCTAssertTrue(
            harness.standardError.text.hasPrefix("Error: codeql-ranges needs --ranges-root"),
            harness.standardError.text
        )
        XCTAssertEqual(loads.values, [], "The usage error comes before loading revisions")

        let rooted = repository.fixture.harness()
        let arguments = ["-C", bare.path, "--format", "codeql-ranges", "--ranges-root", "/src", "base"]
        XCTAssertEqual(rooted.run(arguments), 0, rooted.standardError.text)
        let others = ["README.md", "assets/new.json", "config/new.yml"]
        XCTAssertEqual(
            rooted.standardOutput.text,
            try CodeQLExtensionExporter(sourceRoot: "/src")
                .render(analyzedReport(repository), scope: .impact, additionalChangedPaths: others)
        )
    }

    /// Asserts that `standardError` is one warning line that says what it leaves out and mentions `reason`.
    private static func assertOneWarning(
        _ standardError: String,
        mentioning reason: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let lines = standardError.split(separator: "\n")
        XCTAssertEqual(lines.count, 1, standardError, file: file, line: line)
        XCTAssertTrue(
            standardError.hasPrefix("Warning: The ranges leave out changed files FlowDelta cannot parse"),
            standardError,
            file: file,
            line: line
        )
        XCTAssertTrue(standardError.contains(reason), standardError, file: file, line: line)
    }

    /// A saved report without files that compares `base` with `target`.
    private static func report(base: String, target: String) throws -> String {
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity(base),
            target: RevisionIdentity(target),
            files: []
        )
        return try FlowDeltaReportExporter().json(report)
    }

    func testPullRequestCommentUsesTheMermaidOptions() throws {
        let saved = try savedChangeReport()
        let harness = saved.harness()
        let arguments = [
            "--report",
            saved.path,
            "--format",
            "pr-comment",
            "--mermaid-context",
            "0",
            "--mermaid-label-limit",
            "8"
        ]
        XCTAssertEqual(harness.run(arguments), 0, harness.standardError.text)
        let mermaid = ScopedMermaid(contextHops: 0, labelLimit: 8)
        XCTAssertEqual(
            harness.standardOutput.text,
            PullRequestCommentExporter(mermaid: mermaid).render(saved.report, options: options)
        )
        XCTAssertTrue(harness.standardOutput.text.hasPrefix(PullRequestCommentExporter.marker))
    }

    func testMermaidScopeChangedDrawsAScopedDiagram() throws {
        let saved = try savedChangeReport()
        let full = saved.harness()
        XCTAssertEqual(full.run(["--report", saved.path, "--format", "mermaid", "--mermaid-context", "3"]), 0)
        XCTAssertEqual(full.standardOutput.text, FlowDeltaReportExporter().mermaid(saved.report))

        let scoped = saved.harness()
        let arguments = [
            "--report",
            saved.path,
            "--format",
            "mermaid",
            "--mermaid-scope",
            "changed",
            "--mermaid-context",
            "2",
            "--mermaid-label-limit",
            "12"
        ]
        XCTAssertEqual(scoped.run(arguments), 0, scoped.standardError.text)
        XCTAssertEqual(
            scoped.standardOutput.text,
            ScopedMermaid(contextHops: 2, labelLimit: 12).render(saved.report, options: options)
        )
        XCTAssertTrue(scoped.standardOutput.text.hasPrefix("---\nconfig:\n  layout: dagre\n"))
    }

    func testEmitWritesSARIFAndRangesFromOneAnalysis() throws {
        let repository = try ChangeRepository(test: self)
        let output = try temporaryDirectory()
        let sarif = output.appending(path: "report.sarif")
        let ranges = output.appending(path: "ranges.json")
        let harness = repository.fixture.harness()
        let status = harness.run([
            "-C", repository.path, "--emit", "sarif=\(sarif.path)", "--emit", "ranges=\(ranges.path)", "base"
        ])
        XCTAssertEqual(status, 0, harness.standardError.text)
        let report = try analyzedReport(repository)
        XCTAssertEqual(
            try String(contentsOf: sarif, encoding: .utf8),
            try SARIFExporter(toolVersion: FlowDeltaVersion.current).render(report)
        )
        let others = ["README.md", "assets/new.json", "config/new.yml"]
        XCTAssertEqual(
            try String(contentsOf: ranges, encoding: .utf8),
            try AffectedRanges(report: report, scope: .impact, additionalChangedPaths: others).json()
        )
        XCTAssertTrue(harness.standardOutput.text.hasPrefix("CHANGE"), harness.standardOutput.text)
    }

    func testOneJobMatchesTheDefaultByteForByte() throws {
        let repository = try ChangeRepository(test: self)
        for index in 0 ..< 6 {
            try repository.fixture.write(
                "func step\(index)(x: Int) -> Int {\n    let y = x + \(index)\n    if y > 1 { return y }\n    return 0\n}\n",
                to: "Sources/Steps/Step\(index).swift"
            )
        }
        try repository.fixture.commit("steps")
        var outputs: [String] = []
        for arguments in [[], ["--jobs", "1"], ["--jobs", "3"]] {
            let harness = repository.fixture.harness()
            let status = harness
                .run(["-C", repository.path, "--format", "json", "--walkthrough"] + arguments + ["base"])
            XCTAssertEqual(status, 0, harness.standardError.text)
            outputs.append(harness.standardOutput.text)
        }
        XCTAssertEqual(outputs[1], outputs[0])
        XCTAssertEqual(outputs[2], outputs[0])
        XCTAssertTrue(outputs[0].contains("step5"))
    }

    func testInvalidFormatOptionsAreUsageErrors() {
        let invalid: [(arguments: [String], message: String)] = [
            (["--format", "yaml", "main"], "Error: "),
            (["--emit", "sarif", "main"], "Error: "),
            (["--mermaid-scope", "partial", "main"], "Error: "),
            (["--range-scope", "everything", "main"], "Error: "),
            (["--jobs", "0", "main"], "Error: --jobs must be at least 1."),
            (["--jobs=-2", "main"], "Error: --jobs must be at least 1."),
            (["--width=-3", "main"], "Error: --width must be 0 (no limit) or more."),
            (["--mermaid-context=-1", "main"], "Error: --mermaid-context must be 0 or more."),
            (["--mermaid-label-limit", "0", "main"], "Error: --mermaid-label-limit must be at least 1."),
            (["--ranges-root", "", "main"], "Error: --ranges-root cannot be empty.")
        ]
        for (arguments, message) in invalid {
            let harness = CommandHarness()
            XCTAssertEqual(harness.run(arguments), 64, "\(arguments)")
            XCTAssertTrue(
                harness.standardError.text.hasPrefix(message),
                "\(arguments): \(harness.standardError.text)"
            )
        }
    }

    func testJobsSetTheAnalysisConcurrency() throws {
        let repository = try ChangeRepository(test: self)
        let widths = RecordedValues()
        for arguments in [["--jobs", "3"], []] {
            var harness = repository.fixture.harness()
            let start = harness.context.startAnalysis
            harness.context.startAnalysis = { analyzer, comparison, maximumConcurrency in
                widths.append(maximumConcurrency)
                return start(analyzer, comparison, maximumConcurrency)
            }
            XCTAssertEqual(harness.run(["-C", repository.path, "--format", "json"] + arguments + ["base"]), 0)
        }
        XCTAssertEqual(widths.values, [3, ProcessInfo.processInfo.activeProcessorCount])
    }

    func testEveryAnalyzeOptionHasHelp() throws {
        let help = FlowDeltaCommand.helpMessage(for: AnalyzeCommand.self, columns: 200)
        let lines = help.components(separatedBy: "\n")
        let options = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("OPTIONS:") })
        var checked = 0
        for (index, line) in lines.enumerated().dropFirst(options + 1) where line.hasPrefix("  -") {
            let described = line.trimmingCharacters(in: .whitespaces).contains("  ")
                || lines[index + 1].hasPrefix(String(repeating: " ", count: 8))
            XCTAssertTrue(described, "No help for: \(line)")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 15)
        for option in [
            "--fail-on",
            "--color",
            "--width",
            "--show-unchanged",
            "--jobs",
            "--timings",
            "--range-scope",
            "--ranges-root",
            "--mermaid-scope",
            "--mermaid-context",
            "--mermaid-label-limit"
        ] {
            XCTAssertTrue(help.contains(option), option)
        }
        for value in [
            "sarif",
            "ranges",
            "codeql-ranges",
            "pr-comment",
            // ArgumentParser 0.x prints "(default: auto)" and 1.x "(values: …; default: auto)".
            "default: auto)",
            "default: impact)",
            "default: full)",
            "default: table)"
        ] {
            XCTAssertTrue(help.contains(value), value)
        }
        XCTAssertTrue(help.contains("top level as checked out where CodeQL runs"), help)
        XCTAssertTrue(help.contains("monorepo"), help)
        let root = FlowDeltaCommand.helpMessage(columns: 200)
        XCTAssertTrue(root.contains("flowdelta analyze <revision>"), root)
    }

    /// The report `flowdelta -C <repository> base` makes, read back from its JSON output.
    private func analyzedReport(_ repository: ChangeRepository) throws -> RevisionFlowDeltaReport {
        let harness = repository.fixture.harness()
        XCTAssertEqual(harness.run(["-C", repository.path, "--format", "json", "base"]), 0)
        return try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(harness.standardOutput.text.utf8))
            .report
    }
}

/// Integers appended from any thread.
private final class RecordedValues: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Int] = []

    var values: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func append(_ value: Int) {
        lock.lock()
        recorded.append(value)
        lock.unlock()
    }
}
