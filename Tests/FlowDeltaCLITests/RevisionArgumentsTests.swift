import ArgumentParser
@testable import FlowDeltaCommandLine
import FlowDeltaCore
import XCTest

final class RevisionArgumentsTests: XCTestCase {
    func testPositionalRevisionsCompareCommits() throws {
        XCTAssertEqual(try spec(["main", "feature"]), .commits("main", "feature"))
        XCTAssertEqual(try spec(["main"]), .commits("main", "HEAD"))
        XCTAssertEqual(try spec(["analyze", "main"]), .commits("main", "HEAD"))
    }

    func testTwoDotRangeComparesItsSides() throws {
        XCTAssertEqual(try spec(["main..feature"]), .commits("main", "feature"))
        XCTAssertEqual(try spec(["main.."]), .commits("main", "HEAD"))
        XCTAssertEqual(try spec(["..feature"]), .commits("HEAD", "feature"))
    }

    func testThreeDotRangeComparesTheMergeBaseWithTheTarget() throws {
        XCTAssertEqual(
            try spec(["main...feature"]),
            try RevisionSpec(base: .mergeBase("main", "feature"), target: .commit("feature"))
        )
        XCTAssertEqual(
            try spec(["analyze", "main..."]),
            try RevisionSpec(base: .mergeBase("main", "HEAD"), target: .commit("HEAD"))
        )
    }

    func testWorkingStateFlagsCompareTheIndexAndTheWorkingTree() throws {
        XCTAssertEqual(try spec(["--staged"]), try RevisionSpec(base: .commit("HEAD"), target: .index))
        XCTAssertEqual(try spec(["--staged", "main"]), try RevisionSpec(base: .commit("main"), target: .index))
        XCTAssertEqual(try spec(["--unstaged"]), try RevisionSpec(base: .index, target: .workingTree))
        XCTAssertEqual(try spec(["--worktree"]), try RevisionSpec(base: .commit("HEAD"), target: .workingTree))
        XCTAssertEqual(
            try spec(["--worktree", "main"]),
            try RevisionSpec(base: .commit("main"), target: .workingTree)
        )
        XCTAssertEqual(
            try spec(["main", "--worktree"]),
            try RevisionSpec(base: .commit("main"), target: .workingTree)
        )
    }

    func testRevisionCombinationsThatNameNoComparisonAreUsageErrors() {
        let invalid: [[String]] = [
            [],
            ["analyze"],
            ["main..feature", "other"],
            ["main", "feature..other"],
            ["main..feature..other"],
            ["..."],
            ["main....feature"],
            ["", "feature"],
            ["main", ""],
            ["--staged", "--unstaged"],
            ["--staged", "--worktree"],
            ["--unstaged", "main"],
            ["--staged", "main", "feature"],
            ["--worktree", "main..feature"],
            ["--worktree", "main...feature"],
            ["main", "feature", "extra"]
        ]
        for arguments in invalid {
            XCTAssertThrowsError(try FlowDeltaCommand.parseAsRoot(arguments), "\(arguments)") { error in
                XCTAssertEqual(FlowDeltaCommand.exitCode(for: error).rawValue, 64, "\(arguments)")
            }
        }
    }

    func testUsageErrorsExplainWhatIsMissing() {
        let harness = CommandHarness()
        XCTAssertEqual(harness.run([]), 64)
        XCTAssertTrue(harness.standardError.text.contains("Missing a base revision"), harness.standardError.text)
        XCTAssertEqual(harness.standardOutput.text, "")

        let range = CommandHarness()
        XCTAssertEqual(range.run(["main..feature", "other"]), 64)
        XCTAssertTrue(range.standardError.text.contains("main..feature"), range.standardError.text)
        XCTAssertTrue(range.standardError.text.contains("Usage: flowdelta analyze"), range.standardError.text)
    }

    private func spec(_ arguments: [String]) throws -> RevisionSpec {
        let command = try XCTUnwrap(FlowDeltaCommand.parseAsRoot(arguments) as? AnalyzeCommand)
        return try command.revisions.spec()
    }
}
