@testable import FlowDeltaCommandLine
import FlowDeltaCore
import Foundation
import XCTest

final class TimingsTests: XCTestCase {
    func testMillisecondsKeepWholeMicroseconds() {
        XCTAssertEqual(StageTimings.milliseconds(.zero), "0.000")
        XCTAssertEqual(StageTimings.milliseconds(.nanoseconds(999)), "0.000")
        XCTAssertEqual(StageTimings.milliseconds(.microseconds(1500)), "1.500")
        XCTAssertEqual(StageTimings.milliseconds(.milliseconds(12) + .microseconds(34)), "12.034")
        XCTAssertEqual(StageTimings.milliseconds(.seconds(2) + .microseconds(7)), "2000.007")
        XCTAssertEqual(StageTimings.milliseconds(.zero - .seconds(1)), "0.000")
    }

    func testJSONSortsStagesAndAddsTheTotal() {
        let start = ContinuousClock.now
        var timings = StageTimings(start: start)
        timings.record("write", .milliseconds(3))
        timings.record("analysis", .microseconds(1250))
        timings.record("write", .milliseconds(1))
        XCTAssertEqual(
            timings.json(end: start + .milliseconds(10)),
            "{\"analysis\":1.250,\"total\":10.000,\"write\":4.000}\n"
        )
    }

    func testMeasureRecordsAStageThatThrows() {
        var timings = StageTimings()
        XCTAssertThrowsError(try timings.measure("render") { throw CancellationError() })
        XCTAssertEqual(timings.durations.keys.sorted(), ["render"])
        XCTAssertEqual(timings.measure("render") { 7 }, 7)
        XCTAssertEqual(timings.durations.keys.sorted(), ["render"])
    }

    func testMilestonesSplitTheAnalysisIntoStages() {
        let start = ContinuousClock.now
        var milestones = AnalysisMilestones(start: start)
        XCTAssertEqual(milestones.stages, [:], "Unfinished")
        milestones.observe(.started(fileCount: 2), at: start + .milliseconds(1))
        milestones.observe(.fileTriaged(path: "a.swift", changes: []), at: start + .milliseconds(20))
        milestones.observe(.fileTriaged(path: "b.swift", changes: []), at: start + .milliseconds(21))
        milestones.observe(.callGraph(CallGraph(nodes: [], edges: [])), at: start + .milliseconds(50))
        milestones.observe(.concerns([]), at: start + .milliseconds(55))
        milestones.observe(.finished(Self.emptyReport), at: start + .milliseconds(60))
        XCTAssertEqual(milestones.stages, [
            "analysis": .milliseconds(60),
            "parseAndTriage": .milliseconds(21),
            "functionDeltas": .milliseconds(29),
            "concerns": .milliseconds(10)
        ])
    }

    func testTimingsWriteOneJSONObjectToStandardErrorLast() throws {
        let repository = try ChangeRepository(test: self)
        let plain = repository.fixture.harness()
        XCTAssertEqual(plain.run(["-C", repository.path, "--format", "json", "base"]), 0)

        let timed = repository.fixture.harness()
        XCTAssertEqual(timed.run(["-C", repository.path, "--format", "json", "--timings", "base"]), 0)
        XCTAssertEqual(timed.standardOutput.text, plain.standardOutput.text)
        let stages = try Self.stages(in: timed.standardError.text)
        XCTAssertEqual(stages.keys.sorted(), [
            "analysis", "concerns", "firstFunctionDelta", "functionDeltas", "loadRevisions", "parseAndTriage",
            "render", "total", "write"
        ])
        XCTAssertTrue(stages.values.allSatisfy { $0 >= 0 })
        let total = try XCTUnwrap(stages["total"])
        XCTAssertGreaterThanOrEqual(total, try XCTUnwrap(stages["analysis"]) + XCTUnwrap(stages["loadRevisions"]))

        let ranges = repository.fixture.harness()
        XCTAssertEqual(ranges.run(["-C", repository.path, "--format", "ranges", "--timings", "base"]), 0)
        XCTAssertNotNil(try Self.stages(in: ranges.standardError.text)["changedPaths"])
    }

    func testTimingsOfASavedReportFollowTheGate() throws {
        let saved = try savedChangeReport()
        let harness = saved.harness()
        XCTAssertEqual(harness.run(["--report", saved.path, "--timings", "--fail-on", "removed"]), 2)
        let lines = harness.standardError.text.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 3, harness.standardError.text)
        XCTAssertEqual(lines.first, "--fail-on tripped: removed")
        XCTAssertEqual(try Self.stages(in: harness.standardError.text).keys.sorted(), [
            "readReport", "render", "total", "write"
        ])
    }

    /// The stage times in the last line of `standardError`, which must be a JSON object with sorted keys.
    private static func stages(in standardError: String) throws -> [String: Double] {
        let line = try XCTUnwrap(standardError.split(separator: "\n").last.map(String.init))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Double])
        let keys = line.dropFirst().split(separator: ",").map { $0.split(separator: ":")[0] }
        XCTAssertEqual(keys, keys.sorted(), line)
        XCTAssertTrue(standardError.hasSuffix("}\n"), standardError)
        return object
    }

    private static let emptyReport = RevisionFlowDeltaReport(
        base: RevisionIdentity("base"),
        target: RevisionIdentity("target"),
        files: [],
        diagnostics: []
    )
}
