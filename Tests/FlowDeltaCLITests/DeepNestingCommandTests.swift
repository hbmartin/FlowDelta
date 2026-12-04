@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// `flowdelta analyze` on a change that nests calls far deeper than the analysis allows writes every output, reports
/// the file's error and exits 1 instead of overflowing a stack, while input within the limit round-trips as JSON.
final class DeepNestingCommandTests: XCTestCase {
    func testADeeplyNestedFileFailsItsAnalysisWithoutCrashing() throws {
        let fixture = try nestedFixture(nesting: 5000)
        let directory = fixture.directory.path
        let harness = fixture.harness()

        let status = try onSmallStack {
            harness.run([
                "analyze", "--format", "json", "-o", "\(directory)/full.json",
                "--emit", "sarif=\(directory)/out.sarif", "--emit", "markdown=\(directory)/out.md",
                "--emit", "pr-comment=\(directory)/comment.md", "--walkthrough", "--paths", "HEAD~1", "HEAD"
            ])
        }

        let message = "Could not analyze Nested.swift: nestingLimitExceeded(limit: \(AnalysisLimits.maximumSyntaxDepth))."
        XCTAssertEqual(status, 1)
        XCTAssertEqual(harness.standardError.text, "Analysis failed in Nested.swift: \(message)\n")
        let full = try JSONDecoder().decode(
            FlowDeltaJSONDocument.self,
            from: Data(contentsOf: fixture.directory.appending(path: "full.json"))
        ).report
        let error = try XCTUnwrap(full.diagnostics.first)
        XCTAssertEqual(full.diagnostics.count, 1)
        XCTAssertEqual(error.severity, .error)
        XCTAssertEqual(error.code, .resourceLimit)
        XCTAssertEqual(error.message, message)
        XCTAssertEqual(error.path, "Nested.swift")
        let nested = try XCTUnwrap(full.files.first { $0.comparison.path == "Nested.swift" })
        XCTAssertEqual(nested.diagnostics, [error])
        // The base's f and g are not listed as removed: a file that fails on either side lists no change.
        XCTAssertEqual(nested.entityChanges, [])
        XCTAssertEqual(full.entityChanges.compactMap(\.new?.name), ["other"])
        XCTAssertEqual(full.files.first { $0.comparison.path == "Other.swift" }?.functionDeltas.count, 1)
        let markdown = try String(contentsOfFile: "\(directory)/out.md", encoding: .utf8)
        let comment = try String(contentsOfFile: "\(directory)/comment.md", encoding: .utf8)
        let sarif = try String(contentsOfFile: "\(directory)/out.sarif", encoding: .utf8)
        for (name, text) in [("markdown", markdown), ("comment", comment), ("sarif", sarif)] {
            XCTAssertFalse(text.contains("f(_:)") || text.contains("`g()`") || text.contains("\"g()"), name)
        }
        XCTAssertTrue(markdown.contains("0 added, 0 removed, 1 modified"), markdown)
        XCTAssertTrue(comment.contains("**0** removed"), comment)

        let summary = fixture.run(["analyze", "--json-detail", "summary", "--format", "json", "HEAD~1", "HEAD"])
        XCTAssertEqual(summary.status, 1)
        let diagnostics = try decode(FlowDeltaJSONSummary.self, from: summary.output).report.diagnostics
        XCTAssertEqual(diagnostics.map(\.message), [message])

        // The stack still carries Nested.swift's change, so that it rebuilds the branch, but in a slice of its own
        // with no member: no concern takes in the file.
        let stack = fixture.harness()
        let stackStatus = try onSmallStack { stack.run(["stack", "--format", "json", "HEAD~1..HEAD"]) }
        XCTAssertEqual(stackStatus, 1)
        let plan = try JSONSerialization.jsonObject(with: Data(stack.standardOutput.text.utf8)) as? [String: Any]
        let slices = try XCTUnwrap(plan?["slices"] as? [[String: Any]])
        let paths = slices.map { slice in
            ((slice["files"] as? [[String: Any]]) ?? []).compactMap { $0["newPath"] as? String }
        }
        let members = slices.map { slice in
            ((slice["members"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
        }
        XCTAssertEqual(paths, [["Nested.swift"], ["Other.swift"]])
        XCTAssertEqual(members, [[], ["Other.swift"]])
    }

    func testInputAtTheNestingLimitRoundTripsAFullJSONReport() throws {
        // 58 nested calls nest the Swift file 238 levels deep, within the limit of 240.
        let fixture = try nestedFixture(nesting: 58)
        let saved = try fixture.saveReport(["HEAD~1", "HEAD"], as: "full.json")

        let replay = fixture.run(["analyze", "--report", saved, "--format", "markdown"])
        XCTAssertEqual(replay.status, 0, replay.error)
        let stack = fixture.run(["stack", "--report", saved, "--format", "json"])
        XCTAssertEqual(stack.status, 0, stack.error)
        let report = try fixture.report(["HEAD~1", "HEAD"])
        XCTAssertTrue(report.diagnostics.isEmpty)
        XCTAssertEqual(report.functionDeltas.compactMap(\.entityChange.new?.name).sorted(), ["g", "other"])

        // One more call nests it 242 levels deep.
        let over = try nestedFixture(nesting: 59).run(["analyze", "--format", "json", "HEAD~1", "HEAD"])
        XCTAssertEqual(over.status, 1)
        let limit = AnalysisLimits.maximumSyntaxDepth
        XCTAssertTrue(over.error.contains("nestingLimitExceeded(limit: \(limit))"), over.error)
    }

    func testEveryCommandRunsAtTheNestingLimitOnASmallStack() throws {
        let fixture = try nestedFixture(nesting: 58)
        try fixture.git("branch", "left")
        try fixture.git("checkout", "-q", "-b", "right", "HEAD~1")
        try fixture.write(Self.nestedFile(57), to: "Nested.swift")
        try fixture.commit("right")
        let directory = fixture.directory.path
        let saved = "\(directory)/full.json"
        let commands = [
            [
                "analyze", "--format", "json", "-o", saved, "--emit", "sarif=\(directory)/out.sarif",
                "--emit", "markdown=\(directory)/out.md", "--emit", "pr-comment=\(directory)/comment.md",
                "--emit", "mermaid=\(directory)/out.mmd", "--walkthrough", "--paths", "--group-by-concern",
                "left~1", "left"
            ],
            ["analyze", "--group-by-concern", "left~1", "left"],
            ["analyze", "--report", saved, "--format", "markdown", "--walkthrough", "--group-by-concern"],
            ["stack", "--format", "json", "left~1..left"],
            ["stack", "--report", saved, "--format", "markdown"],
            ["paths", "--function", "g", "--format", "json", "left~1..left"],
            ["paths", "--report", saved, "--function", "g"],
            ["explain", "--function", "g", "--paths", "left~1..left"],
            ["explain", "--report", saved, "--function", "g", "--format", "json"],
            ["conflicts", "--format", "json", "left", "right"],
            ["interdiff", "--all", "left~1..left", "left~1..right"],
            ["interdiff", "--from-report", saved, "--to-report", saved, "--format", "json"]
        ]

        for arguments in commands {
            let harness = fixture.harness()
            let status = try onSmallStack { harness.run(arguments) }
            XCTAssertEqual(status, 0, "\(arguments): \(harness.standardError.text)")
            XCTAssertFalse(harness.standardOutput.text.isEmpty && arguments.count < 8, "\(arguments)")
        }
    }

    func testInterdiffOfIterationsAtTheNestingLimitCompletesOnASmallStack() throws {
        let fixture = try iterationsFixture(nesting: 58)
        let previous = try fixture.saveReport(["main..v1"], as: "v1.json")
        let current = try fixture.saveReport(["main..v2"], as: "v2.json")
        let ranges = fixture.harness()
        let reports = fixture.harness()

        let rangesStatus = try onSmallStack { ranges.run(["interdiff", "--format", "json", "main..v1", "main..v2"]) }
        let reportsStatus = try onSmallStack {
            reports.run(["interdiff", "--format", "json", "--from-report", previous, "--to-report", current])
        }

        XCTAssertEqual(rangesStatus, 0, ranges.standardError.text)
        let interdiff = try decode(FlowInterdiff.self, from: ranges.standardOutput.text)
        XCTAssertEqual(interdiff.rows.map { "\($0.marker.symbol) \($0.qualifiedName)" }, ["! g()"])
        XCTAssertTrue(interdiff.diagnostics.isEmpty)
        XCTAssertEqual(reportsStatus, 0, reports.standardError.text)
        XCTAssertEqual(reports.standardOutput.text, ranges.standardOutput.text)
    }

    /// A repository whose second commit changes `g` in `Nested.swift` to return `nesting` nested calls and changes
    /// `other` in `Other.swift`.
    private func nestedFixture(nesting: Int) throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        let nested = String(repeating: "f(", count: nesting) + "1" + String(repeating: ")", count: nesting)
        try fixture.write("func f(_ x: Int) -> Int { x }\nfunc g() -> Int { return 1 }\n", to: "Nested.swift")
        try fixture.write("func other() -> Int { 1 }\n", to: "Other.swift")
        try fixture.commit("base")
        try fixture.write("func f(_ x: Int) -> Int { x }\nfunc g() -> Int { return \(nested) }\n", to: "Nested.swift")
        try fixture.write("func other() -> Int { 2 }\n", to: "Other.swift")
        try fixture.commit("target")
        return fixture
    }

    /// A repository whose branches `v1` and `v2` off `main` change `g` in `Nested.swift` to return `nesting` and
    /// `nesting - 1` nested calls.
    private func iterationsFixture(nesting: Int) throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.git("checkout", "-q", "-b", "main")
        try fixture.write(Self.nestedFile(0), to: "Nested.swift")
        try fixture.commit("base")
        for (branch, calls) in [("v1", nesting), ("v2", nesting - 1)] {
            try fixture.git("checkout", "-q", "-b", branch, "main")
            try fixture.write(Self.nestedFile(calls), to: "Nested.swift")
            try fixture.commit(branch)
        }
        return fixture
    }

    /// `Nested.swift` with `g` returning `calls` nested calls.
    private static func nestedFile(_ calls: Int) -> String {
        let nested = String(repeating: "f(", count: calls) + "1" + String(repeating: ")", count: calls)
        return "func f(_ x: Int) -> Int { x }\nfunc g() -> Int { return \(nested) }\n"
    }
}

/// Runs `body` on a new thread with a 512 KB stack, the size of the stacks of Swift concurrency's and Dispatch's
/// threads on Darwin, waits for it and returns its result.
private func onSmallStack<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) throws -> Value {
    let box = ResultBox<Value>()
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        box.result = Result { try body() }
        done.signal()
    }
    thread.stackSize = 512 * 1024
    thread.start()
    done.wait()
    return try box.result.get()
}

private final class ResultBox<Value>: @unchecked Sendable {
    var result: Result<Value, any Error> = .failure(CancellationError())
}
