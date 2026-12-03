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
                "--walkthrough", "--paths", "HEAD~1", "HEAD"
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
        XCTAssertEqual(full.files.first { $0.comparison.path == "Nested.swift" }?.diagnostics, [error])
        XCTAssertEqual(full.files.first { $0.comparison.path == "Other.swift" }?.functionDeltas.count, 1)
        for name in ["out.sarif", "out.md"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: "\(directory)/\(name)"), name)
        }

        let summary = fixture.run(["analyze", "--json-detail", "summary", "--format", "json", "HEAD~1", "HEAD"])
        XCTAssertEqual(summary.status, 1)
        let diagnostics = try decode(FlowDeltaJSONSummary.self, from: summary.output).report.diagnostics
        XCTAssertEqual(diagnostics.map(\.message), [message])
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
