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

final class TerminalTests: XCTestCase {
    private static let escape = "\u{1B}["

    func testColorAutoPaintsOnlyATerminalStandardOutput() throws {
        let saved = try savedChangeReport()
        let colored = saved.harness(terminal: true, environment: ["TERM": "xterm-256color"])
        XCTAssertEqual(colored.run(["--report", saved.path]), 0, colored.standardError.text)
        XCTAssertTrue(colored.standardOutput.text.contains(Self.escape), colored.standardOutput.text)
        XCTAssertEqual(colored.standardOutput.text, try saved.table(style: .ansi))

        let cases: [(terminal: Bool, environment: [String: String])] = [
            (false, ["TERM": "xterm-256color"]),
            (true, ["TERM": "dumb"]),
            (true, ["TERM": "xterm-256color", "NO_COLOR": "1"])
        ]
        for (terminal, environment) in cases {
            let plain = saved.harness(terminal: terminal, environment: environment)
            XCTAssertEqual(plain.run(["--report", saved.path]), 0, plain.standardError.text)
            XCTAssertEqual(plain.standardOutput.text, try saved.table(), "\(terminal) \(environment)")
        }
        let emptyNoColor = saved.harness(terminal: true, environment: ["TERM": "xterm", "NO_COLOR": ""])
        XCTAssertEqual(emptyNoColor.run(["--report", saved.path]), 0)
        XCTAssertEqual(emptyNoColor.standardOutput.text, try saved.table(style: .ansi))
    }

    func testColorAutoLeavesFilesPlain() throws {
        let saved = try savedChangeReport()
        let output = saved.directory.appending(path: "table.txt")
        let harness = saved.harness(terminal: true, environment: ["TERM": "xterm"])
        XCTAssertEqual(harness.run(["--report", saved.path, "-o", output.path]), 0, harness.standardError.text)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), try saved.table())
        XCTAssertEqual(harness.standardOutput.text, "")
    }

    func testColorAlwaysAndNeverOverrideTheTerminalForThePrimaryOutputOnly() throws {
        let saved = try savedChangeReport()
        let emitted = saved.directory.appending(path: "emitted.txt")
        let always = saved.harness(terminal: false, environment: ["TERM": "dumb", "NO_COLOR": "1"])
        let status = always.run(["--report", saved.path, "--color", "always", "--emit", "table=\(emitted.path)"])
        XCTAssertEqual(status, 0, always.standardError.text)
        XCTAssertEqual(always.standardOutput.text, try saved.table(style: .ansi))
        XCTAssertEqual(try String(contentsOf: emitted, encoding: .utf8), try saved.table(), "--emit is never colored")

        let primary = saved.directory.appending(path: "primary.txt")
        let toFile = saved.harness(terminal: false)
        XCTAssertEqual(toFile.run(["--report", saved.path, "--color", "always", "-o", primary.path]), 0)
        XCTAssertEqual(try String(contentsOf: primary, encoding: .utf8), try saved.table(style: .ansi))

        let never = saved.harness(terminal: true, environment: ["TERM": "xterm"])
        XCTAssertEqual(never.run(["--report", saved.path, "--color", "never"]), 0)
        XCTAssertEqual(never.standardOutput.text, try saved.table())
    }

    func testColorAppliesToTableOutputOnly() throws {
        let saved = try savedChangeReport()
        for format in ["markdown", "json", "mermaid", "sarif", "ranges", "pr-comment"] {
            let harness = saved.harness(terminal: true, environment: ["TERM": "xterm"])
            XCTAssertEqual(harness.run(["--report", saved.path, "--color", "always", "--format", format]), 0, format)
            XCTAssertFalse(harness.standardOutput.text.contains(Self.escape), format)
        }
    }

    func testColorRejectsUnknownModes() {
        let harness = CommandHarness()
        XCTAssertEqual(harness.run(["--color", "sometimes", "main"]), 64)
        XCTAssertTrue(harness.standardError.text.hasPrefix("Error: "), harness.standardError.text)
    }

    func testWidthComesFromATerminalStandardOutputThenColumns() throws {
        let saved = try savedChangeReport()
        let cases: [(terminal: Bool, columns: Int?, environment: [String: String], width: Int?)] = [
            (true, 50, ["COLUMNS": "60"], 50),
            (true, nil, ["COLUMNS": "60"], 60),
            // COLUMNS describes a terminal, so it does not cut output redirected to a file or a pipe.
            (false, 50, ["COLUMNS": "60"], nil),
            (false, nil, ["COLUMNS": "60"], nil),
            (false, 50, [:], nil),
            (true, nil, ["COLUMNS": "wide"], nil),
            (true, 0, ["COLUMNS": "0"], nil)
        ]
        for (terminal, columns, environment, width) in cases {
            var harness = saved.harness(terminal: terminal, environment: environment.merging(["TERM": "dumb"]) { $1 })
            harness.context.standardOutputColumns = columns
            XCTAssertEqual(harness.run(["--report", saved.path]), 0, harness.standardError.text)
            XCTAssertEqual(
                harness.standardOutput.text,
                try saved.table(width: width),
                "\(terminal) \(String(describing: columns)) \(environment)"
            )
        }
    }

    func testWidthOptionOverridesTheTerminalForThePrimaryOutputOnly() throws {
        let saved = try savedChangeReport()
        let file = saved.directory.appending(path: "table.txt")
        let environment = ["COLUMNS": "60", "NO_COLOR": "1"]
        var explicit = saved.harness(terminal: true, environment: environment)
        explicit.context.standardOutputColumns = 50
        XCTAssertEqual(explicit.run(["--report", saved.path, "--width", "45", "--emit", "table=\(file.path)"]), 0)
        XCTAssertEqual(explicit.standardOutput.text, try saved.table(width: 45))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), try saved.table(), "--emit is never cut")
        XCTAssertNotEqual(try saved.table(width: 45), try saved.table())

        let primary = saved.directory.appending(path: "primary.txt")
        let toFile = saved.harness(environment: environment)
        XCTAssertEqual(toFile.run(["--report", saved.path, "--width", "45", "-o", primary.path]), 0)
        XCTAssertEqual(try String(contentsOf: primary, encoding: .utf8), try saved.table(width: 45))

        var unlimited = saved.harness(terminal: true, environment: environment)
        unlimited.context.standardOutputColumns = 50
        XCTAssertEqual(unlimited.run(["--report", saved.path, "--width", "0"]), 0)
        XCTAssertEqual(unlimited.standardOutput.text, try saved.table())

        var detected = saved.harness(terminal: true, environment: environment)
        detected.context.standardOutputColumns = 50
        XCTAssertEqual(detected.run(["--report", saved.path, "--emit", "table=\(file.path)"]), 0)
        XCTAssertEqual(detected.standardOutput.text, try saved.table(width: 50))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), try saved.table(), "auto width is for stdout")

        let negative = CommandHarness()
        XCTAssertEqual(negative.run(["--width=-1", "main"]), 64)
        XCTAssertTrue(
            negative.standardError.text.hasPrefix("Error: --width must be 0 (no limit) or more."),
            negative.standardError.text
        )
    }

    func testShowUnchangedListsUnchangedEntities() throws {
        let saved = try savedChangeReport()
        let hidden = saved.harness()
        XCTAssertEqual(hidden.run(["--report", saved.path]), 0, hidden.standardError.text)
        XCTAssertFalse(hidden.standardOutput.text.contains("unchangedHelper"), hidden.standardOutput.text)
        XCTAssertFalse(hidden.standardOutput.text.contains("UNCHANGED"), hidden.standardOutput.text)

        let shown = saved.harness()
        XCTAssertEqual(shown.run(["--report", saved.path, "--show-unchanged"]), 0)
        XCTAssertTrue(shown.standardOutput.text.contains("unchangedHelper"), shown.standardOutput.text)
        XCTAssertEqual(
            shown.standardOutput.text,
            try FlowDeltaReportExporter().render(saved.report, format: .table, options: .default)
        )

        let markdown = saved.harness()
        XCTAssertEqual(markdown.run(["--report", saved.path, "--format", "markdown"]), 0)
        XCTAssertFalse(markdown.standardOutput.text.contains("unchangedHelper"), markdown.standardOutput.text)
    }

    func testProgressDrawsOnATerminalStandardErrorAndIsCleared() throws {
        let repository = try ChangeRepository(test: self)
        let report = try temporaryDirectory().appending(path: "report.json")
        var harness = repository.fixture.harness()
        harness.context.standardErrorIsTerminal = true
        XCTAssertEqual(harness.run(["-C", repository.path, "--format", "json", "-o", report.path, "base"]), 0)
        let progress = harness.standardError.text
        XCTAssertTrue(progress.hasPrefix("\r"), progress.debugDescription)
        XCTAssertTrue(progress.contains("files triaged"), progress.debugDescription)
        XCTAssertTrue(progress.hasSuffix(ProgressLine.clearSequence), progress.debugDescription)
        XCTAssertFalse(progress.contains("\n"), progress.debugDescription)
        XCTAssertEqual(harness.standardOutput.text, "")

        var onTerminal = repository.fixture.harness()
        onTerminal.context.standardErrorIsTerminal = true
        onTerminal.context.standardOutputIsTerminal = true
        XCTAssertEqual(onTerminal.run(["-C", repository.path, "base"]), 0)
        XCTAssertTrue(onTerminal.standardError.text.hasSuffix(ProgressLine.clearSequence))
    }

    func testProgressIsOffWithoutAnInteractiveStandardError() throws {
        let repository = try ChangeRepository(test: self)
        let report = try temporaryDirectory().appending(path: "report.json")
        let quiet = repository.fixture.harness()
        XCTAssertEqual(quiet.run(["-C", repository.path, "--format", "json", "-o", report.path, "base"]), 0)
        XCTAssertEqual(quiet.standardError.text, "")

        var piped = repository.fixture.harness()
        piped.context.standardErrorIsTerminal = true
        XCTAssertEqual(piped.run(["-C", repository.path, "--format", "json", "base"]), 0)
        XCTAssertEqual(piped.standardError.text, "", "json piped from standard output")

        var dumb = repository.fixture.harness()
        dumb.context.standardErrorIsTerminal = true
        dumb.context.environment["TERM"] = "dumb"
        XCTAssertEqual(dumb.run(["-C", repository.path, "-o", report.path, "base"]), 0)
        XCTAssertEqual(dumb.standardError.text, "")
    }

    func testProgressLineCountsFilesAndFunctions() {
        var progress = AnalysisProgress()
        XCTAssertEqual(progress.observe(.started(fileCount: 2)), "Parsing 2 files…")
        XCTAssertEqual(progress.observe(.fileTriaged(path: "a.swift", changes: [])), "1 of 2 files triaged")
        XCTAssertEqual(progress.observe(.fileTriaged(path: "b.swift", changes: [])), "2 of 2 files triaged")
        XCTAssertEqual(progress.observe(.callGraph(CallGraph(nodes: [], edges: []))), "Grouping concerns…")
        XCTAssertNil(progress.observe(.concerns([])))
    }

    func testProgressLineIsClippedToStandardErrorsWidth() {
        let output = CapturedOutput()
        var line = ProgressLine(stream: output.stream, columns: 12)
        line.observe(.started(fileCount: 123_456))
        line.clear()
        XCTAssertEqual(output.text, "\rParsing 12…\u{1B}[K" + ProgressLine.clearSequence)

        let terminal = { (columns: Int?, environment: [String: String]) -> Int? in
            var harness = CommandHarness(environment: environment)
            harness.context.standardErrorColumns = columns
            return Terminal(context: harness.context).standardErrorWidth
        }
        XCTAssertEqual(terminal(70, ["COLUMNS": "100"]), 70)
        XCTAssertEqual(terminal(nil, ["COLUMNS": "100"]), 100)
        XCTAssertEqual(terminal(nil, [:]), 80, "An unknown width is taken to be the common 80 columns")
    }

    func testProgressDrawsWithinTheTerminalOfStandardError() throws {
        let repository = try ChangeRepository(test: self)
        let report = try temporaryDirectory().appending(path: "report.json")
        var harness = repository.fixture.harness()
        harness.context.standardErrorIsTerminal = true
        harness.context.standardErrorColumns = 10
        XCTAssertEqual(harness.run(["-C", repository.path, "-o", report.path, "base"]), 0)
        let drawn = harness.standardError.text.components(separatedBy: "\r").filter { !$0.isEmpty }
        XCTAssertFalse(drawn.isEmpty)
        for line in drawn {
            let text = line.replacingOccurrences(of: "\u{1B}[K", with: "")
            XCTAssertLessThanOrEqual(DisplayWidth.columns(of: text), 9, line.debugDescription)
        }
    }

    func testTerminalColumnsReadTheWindowSize() throws {
        let pipe = Pipe()
        XCTAssertNil(Terminal.columns(of: pipe.fileHandleForWriting.fileDescriptor))
        #if canImport(Darwin)
            try assertColumnsOfAPseudoTerminal()
        #endif
    }

    #if canImport(Darwin)
        /// Sets a pseudo-terminal's window size and reads its width back.
        private func assertColumnsOfAPseudoTerminal() throws {
            let primary = posix_openpt(O_RDWR | O_NOCTTY)
            guard primary >= 0 else { throw XCTSkip("No pseudo-terminal available") }
            defer { close(primary) }
            XCTAssertEqual(grantpt(primary), 0)
            XCTAssertEqual(unlockpt(primary), 0)
            let name = try XCTUnwrap(ptsname(primary).map { String(cString: $0) })
            let secondary = open(name, O_RDWR | O_NOCTTY)
            XCTAssertGreaterThanOrEqual(secondary, 0)
            defer { close(secondary) }
            var size = winsize(ws_row: 24, ws_col: 97, ws_xpixel: 0, ws_ypixel: 0)
            XCTAssertEqual(withUnsafeMutablePointer(to: &size) { ioctl(secondary, numericCast(TIOCSWINSZ), $0) }, 0)
            XCTAssertEqual(Terminal.columns(of: secondary), 97)
        }
    #endif

    /// Only a smoke check: under XCTest the streams are rarely terminals, so this mostly compares nil with nil.
    func testLiveContextReadsTheProcessTerminals() {
        let context = CommandContext.live()
        XCTAssertEqual(context.standardErrorIsTerminal, isatty(STDERR_FILENO) != 0)
        XCTAssertEqual(context.standardOutputColumns, Terminal.columns(of: STDOUT_FILENO))
        XCTAssertEqual(context.standardErrorColumns, Terminal.columns(of: STDERR_FILENO))
    }
}

/// A repository whose `base` tag and `HEAD` differ in source and other files:
///
/// - `Sources/Deeply/Nested/Directory/Structure/Accounts.swift` modifies `balance` (so later statements are
///   affected), keeps `unchangedHelper`, removes `removedLater` and adds `added`;
/// - `Sources/Shapes.swift` modifies `area`;
/// - `README.md` changes, `notes.txt` is deleted, `config/old.yml` is renamed to `config/new.yml`, and
///   `assets/new.json` is added.
struct ChangeRepository {
    let fixture: GitFixture

    var path: String {
        fixture.directory.path
    }

    init(test: XCTestCase) throws {
        fixture = try test.temporaryGitFixture()
        try fixture.write(
            """
            func balance(x: Int) -> Int {
                let y = x + 1
                if y > 2 { return y }
                return 0
            }
            func unchangedHelper() -> Int { 7 }
            func removedLater() -> Int { 3 }

            """,
            to: "Sources/Deeply/Nested/Directory/Structure/Accounts.swift"
        )
        try fixture.write("func area(width: Int) -> Int { width * 2 }\n", to: "Sources/Shapes.swift")
        try fixture.write("hello\n", to: "README.md")
        try fixture.write("remove me\n", to: "notes.txt")
        try fixture.write("a: 1\nb: 2\nc: 3\n", to: "config/old.yml")
        try fixture.commit("base")
        try fixture.git("tag", "base")
        try fixture.write(
            """
            func balance(x: Int) -> Int {
                let y = x + 2
                if y > 2 { return y }
                return 0
            }
            func unchangedHelper() -> Int { 7 }
            func added() -> Int { 4 }

            """,
            to: "Sources/Deeply/Nested/Directory/Structure/Accounts.swift"
        )
        try fixture.write("func area(width: Int) -> Int { width * 3 }\n", to: "Sources/Shapes.swift")
        try fixture.write("hello again\n", to: "README.md")
        try fixture.git("rm", "-q", "notes.txt")
        try fixture.git("mv", "config/old.yml", "config/new.yml")
        try fixture.write("{}\n", to: "assets/new.json")
        try fixture.commit("target")
    }
}

/// A report of ``ChangeRepository`` saved with `--format json`, and what the library renders from it.
struct SavedChangeReport {
    let directory: URL
    let path: String
    let report: RevisionFlowDeltaReport

    /// A harness that runs in the report's directory with only `environment`, and whose standard output is a
    /// terminal when `terminal` is true.
    func harness(terminal: Bool = false, environment: [String: String] = [:]) -> CommandHarness {
        var harness = CommandHarness(environment: environment, directory: directory)
        harness.context.standardOutputIsTerminal = terminal
        return harness
    }

    /// The library's table for the report as the command line shows it by default: without unchanged entities.
    func table(style: TerminalStyle = .plain, width: Int? = nil) throws -> String {
        let options = FlowDeltaExportOptions(listsUnchangedEntities: false, maximumWidth: width, style: style)
        return try FlowDeltaReportExporter().render(report, format: .table, options: options)
    }
}

extension XCTestCase {
    /// Analyzes a new ``ChangeRepository`` and saves its JSON report in a new temporary directory.
    func savedChangeReport() throws -> SavedChangeReport {
        let repository = try ChangeRepository(test: self)
        let directory = try temporaryDirectory()
        let report = directory.appending(path: "report.json")
        let harness = repository.fixture.harness()
        let status = harness.run(["-C", repository.path, "--format", "json", "-o", report.path, "base"])
        XCTAssertEqual(status, 0, harness.standardError.text)
        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(contentsOf: report))
        return SavedChangeReport(directory: directory, path: report.path, report: document.report)
    }
}
