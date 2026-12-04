@testable import FlowDeltaCommandLine
import FlowDeltaCore
import Foundation
import XCTest

/// A file whose analysis failed on one side is not presented as analyzed: `stack` plans its change as unanalyzed,
/// `interdiff` does not call its functions changed in only one iteration, and `conflicts` does not claim no
/// findings. Each exits 1 with the analysis error.
final class FailedFileCommandTests: XCTestCase {
    /// The analysis error each command writes, after `label` when it names the analysis that failed.
    private func error(_ label: String = "") -> String {
        "Analysis failed in Nested.swift: \(label)Could not analyze Nested.swift: "
            + "nestingLimitExceeded(limit: \(AnalysisLimits.maximumSyntaxDepth)).\n"
    }

    func testStackPlansAFailedFileAsUnanalyzed() throws {
        let fixture = try branchesFixture()

        let json = fixture.run(["stack", "--format", "json", "main..over"])

        XCTAssertEqual(json.status, 1)
        XCTAssertEqual(json.error, error())
        let plan = try decode(FlowStackPlan.self, from: json.output)
        XCTAssertEqual(plan.slices.map(\.title), ["Unanalyzed changes in `Nested.swift`", "`other`"])
        XCTAssertEqual(plan.slices.map { $0.files.map(\.newPath) }, [["Nested.swift"], ["Other.swift"]])
        let object = try JSONSerialization.jsonObject(with: Data(json.output.utf8)) as? [String: Any]
        let slices = try XCTUnwrap(object?["slices"] as? [[String: Any]])
        XCTAssertEqual(slices.map { $0["isUnanalyzed"] as? Bool }, [true, nil])
        let heading = "1. Unanalyzed changes in `Nested.swift` [unanalyzed]\n   FlowDelta could not analyze this "
            + "file: the slice holds its whole change, and no dependency orders it.\n"
        for format in ["text", "markdown"] {
            let result = fixture.run(["stack", "--format", format, "main..over"])
            XCTAssertEqual(result.status, 1, format)
            XCTAssertTrue(result.output.contains(heading), result.output)
            XCTAssertTrue(result.output.contains("2. `other` [behavioral]\n"), result.output)
        }
        let script = fixture.run(["stack", "--script", "git", "main..over"])
        XCTAssertEqual(script.status, 1)
        let comment = "# 1/2 [unanalyzed] Unanalyzed changes in `Nested.swift`\n"
        XCTAssertTrue(script.output.contains(comment), script.output)
        XCTAssertTrue(script.output.contains("FlowDelta stack slice 1 of 2 (unanalyzed)."), script.output)
        XCTAssertFalse(script.output.contains("1 of 2 (behavioral)"), script.output)
    }

    func testReplayingALegacyFailedRenameDoesNotPlanItsStaleRemoval() throws {
        let fixture = try branchesFixture()
        let healthy = try fixture.report(["main..topic"])
        let original = try XCTUnwrap(healthy.files.first { $0.path == "Nested.swift" })
        let base = try XCTUnwrap(original.comparison.old)
        let target = SourceSnapshot(path: "Moved.swift", revision: healthy.target, language: .swift, text: "oversized")
        let stale = try XCTUnwrap(original.entityChanges.first { $0.kind == .modified }?.old)
        let error = AnalysisDiagnostic(severity: .error, code: .resourceLimit, message: "Too big.", path: target.path)
        let broken = FileFlowDelta(
            comparison: FileComparison(old: base, new: target),
            entityChanges: [EntityChange(kind: .removed, old: stale, new: nil, confidence: nil)],
            functionDeltas: [],
            diagnostics: [error]
        )
        let report = RevisionFlowDeltaReport(
            base: healthy.base,
            target: healthy.target,
            files: [broken],
            diagnostics: [error],
            concerns: healthy.concerns
        )
        let directory = try temporaryDirectory()
        let url = directory.appending(path: "legacy.json")
        try JSONEncoder().encode(report).write(to: url)

        let result = runWithoutGit(["stack", "--report", url.path, "--format", "json"], in: directory)
        let plan = try decode(FlowStackPlan.self, from: result.output)
        let slice = try XCTUnwrap(plan.slices.first)
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.error.contains("Moved.swift"))
        XCTAssertEqual(plan.slices.count, 1)
        XCTAssertEqual(slice.isUnanalyzed, true)
        XCTAssertTrue(slice.members.isEmpty)
        XCTAssertEqual(slice.files.map(\.oldPath), ["Nested.swift"])
        XCTAssertEqual(slice.files.map(\.newPath), ["Moved.swift"])
    }

    func testInterdiffDoesNotCallAFailedFilesFunctionsChangedInOneIteration() throws {
        let fixture = try branchesFixture()
        let note = "Not compared: Nested.swift could not be analyzed in the new iteration, so its functions that only "
            + "one iteration changes are left out."

        for (previous, current, label) in [("topic", "over", "new"), ("over", "topic", "previous")] {
            let json = fixture.run(["interdiff", "--format", "json", "main..\(previous)", "main..\(current)"])
            let text = fixture.run(["interdiff", "main..\(previous)", "main..\(current)"])

            for result in [json, text] {
                XCTAssertEqual(result.status, 1, label)
                let iteration = label.prefix(1).uppercased() + label.dropFirst()
                XCTAssertEqual(result.error, error("\(iteration) iteration: "), label)
            }
            let interdiff = try decode(FlowInterdiff.self, from: json.output)
            XCTAssertEqual(interdiff.rows.map(\.qualifiedName), ["other()"], label)
            let expected = note.replacingOccurrences(of: "new iteration", with: "\(label) iteration")
            let notes = interdiff.diagnostics.filter { $0.severity == .warning }
            XCTAssertEqual(notes.map(\.message), [expected], label)
            XCTAssertEqual(notes.map(\.path), ["Nested.swift"], label)
            XCTAssertFalse(text.output.contains("g()"), text.output)
            XCTAssertTrue(text.output.contains(expected), text.output)
        }
    }

    func testConflictsDoNotClaimNoFindingsWhenAFileFailed() throws {
        let fixture = try branchesFixture()
        let unknown = "Could not analyze Nested.swift, so whether both branches change the same code there is unknown."

        for format in ["text", "markdown"] {
            let result = fixture.run(["conflicts", "--format", format, "topic", "over"])

            XCTAssertEqual(result.status, 1, format)
            XCTAssertEqual(result.error, error("Right branch: "), format)
            XCTAssertFalse(result.output.contains("No findings:"), result.output)
            let path = format == "text" ? "Nested.swift" : "`Nested.swift`"
            XCTAssertTrue(
                result.output.contains(unknown.replacingOccurrences(of: "Nested.swift", with: path)),
                result.output
            )
        }
        let json = fixture.run(["conflicts", "--format", "json", "topic", "over"])
        XCTAssertEqual(json.status, 1)
        let preview = try decode(FlowConflictPreview.self, from: json.output)
        XCTAssertEqual(preview.findings, [])
        let notes = (preview.diagnostics ?? []).filter { $0.severity == .warning }
        XCTAssertEqual(notes.map(\.message), [
            "Unknown overlap in Nested.swift: it could not be analyzed on the right branch, so the preview cannot "
                + "tell where both branches change it."
        ])
        XCTAssertEqual(notes.map(\.path), ["Nested.swift"])
    }

    /// A repository whose `main` has `g` in `Nested.swift` return 1, and two branches off it: `topic` makes `g`
    /// return 2, and `over` makes it return 5,000 nested calls, deeper than the analysis allows, and changes `other`
    /// in `Other.swift`.
    private func branchesFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        let nested = String(repeating: "f(", count: 5000) + "1" + String(repeating: ")", count: 5000)
        try fixture.git("checkout", "-q", "-b", "main")
        try fixture.write(Self.nested("1"), to: "Nested.swift")
        try fixture.write("func other() -> Int { 1 }\n", to: "Other.swift")
        try fixture.commit("base")
        try fixture.git("checkout", "-q", "-b", "topic")
        try fixture.write(Self.nested("2"), to: "Nested.swift")
        try fixture.commit("topic")
        try fixture.git("checkout", "-q", "-b", "over", "main")
        try fixture.write(Self.nested(nested), to: "Nested.swift")
        try fixture.write("func other() -> Int { 2 }\n", to: "Other.swift")
        try fixture.commit("over")
        return fixture
    }

    /// `Nested.swift` with `g` returning `value`.
    private static func nested(_ value: String) -> String {
        "func f(_ x: Int) -> Int { x }\nfunc g() -> Int { return \(value) }\n"
    }
}
