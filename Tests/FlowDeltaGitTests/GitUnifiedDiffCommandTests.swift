import FlowDeltaCore
import FlowDeltaGit
import Foundation
import XCTest

/// `GitUnifiedDiffCommand` builds the commands `GitCLIRevisionProvider` makes its unified diffs with, so a host that
/// runs them gets the provider's diffs.
final class GitUnifiedDiffCommandTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    private let base = String(repeating: "a", count: 40)
    private let target = String(repeating: "b", count: 40)
    private let options = [
        "--literal-pathspecs", "diff", "-U0", "--inter-hunk-context=0", "--no-color", "--no-ext-diff", "--no-textconv"
    ]

    func testEachPairRevisionSpecAllowsHasItsGitDiffCommand() throws {
        XCTAssertEqual(
            try Command.arguments(base: .commit(base), target: .commit(target), path: "Value.swift"),
            options + ["--find-renames", base, target, "--", "Value.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .commit(base), target: .index, path: "Value.swift"),
            options + ["--find-renames", "--cached", base, "--", "Value.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .commit(base), target: .workingTree, path: "Value.swift"),
            options + ["--find-renames", base, "--", "Value.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .index, target: .workingTree, path: "Value.swift"),
            options + ["--find-renames", "--", "Value.swift"]
        )
    }

    func testARenamedFileNamesBothPathsOnce() throws {
        XCTAssertEqual(
            try Command.arguments(
                base: .commit(base),
                target: .commit(target),
                path: "New.swift",
                oldPath: "Old.swift"
            ),
            options + ["--find-renames", base, target, "--", "New.swift", "Old.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .index, target: .workingTree, path: "Same.swift", oldPath: "Same.swift"),
            options + ["--find-renames", "--", "Same.swift"]
        )
    }

    func testPairsRevisionSpecRejectsThrowItsError() {
        let pairs: [(Command.Side, Command.Side, RevisionEndpoint, RevisionEndpoint)] = [
            (.index, .commit(target), .index, .commit(target)),
            (.index, .index, .index, .index),
            (.workingTree, .commit(target), .workingTree, .commit(target)),
            (.workingTree, .index, .workingTree, .index),
            (.workingTree, .workingTree, .workingTree, .workingTree)
        ]
        for (base, target, baseEndpoint, targetEndpoint) in pairs {
            XCTAssertThrowsError(try Command.arguments(base: base, target: target, path: "Value.swift")) { error in
                XCTAssertEqual(
                    error as? RevisionSpecError,
                    .unsupportedComparison(base: baseEndpoint, target: targetEndpoint)
                )
            }
        }
    }

    func testAnUntrackedFileIsComparedWithDevNull() {
        XCTAssertEqual(
            Command.untrackedArguments(path: "New.swift"),
            options + ["--no-index", "--", "/dev/null", "New.swift"]
        )
        XCTAssertEqual(
            Command.options,
            ["-U0", "--inter-hunk-context=0", "--no-color", "--no-ext-diff", "--no-textconv"]
        )
    }

    /// Run in the top level by a git without FlowDelta's environment, the commands print the provider's diffs for every
    /// pair, a renamed file and an untracked one; `--literal-pathspecs` keeps `[id].swift` from matching `i.swift`.
    func testTheCommandsPrintTheProvidersDiffs() async throws {
        let repository = try TemporaryGitRepository()
        let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()
        try repository.write("a\nb\nc\n", to: "[id].swift")
        try repository.write("x\n", to: "i.swift")
        try repository.write(body, to: "Old.swift")
        try repository.commit("base")
        try repository.write("a\nB\nc\n", to: "[id].swift")
        try repository.write("y\n", to: "i.swift")
        try repository.move("Old.swift", to: "New.swift")
        try repository.write(body + "let extra = 0\n", to: "New.swift")
        try repository.commit("target")
        try repository.write("a\nB\nC\n", to: "[id].swift")
        try repository.git(["add", "[id].swift"])
        try repository.write("A\nB\nC\n", to: "[id].swift")
        try repository.write("new\n", to: "u[1].swift")
        let (baseID, headID) = try (repository.objectID("HEAD^"), repository.objectID("HEAD"))
        let comparisons: [(RevisionSpec, Command.Side, Command.Side)] = try [
            (.commits(baseID, headID), .commit(baseID), .commit(headID)),
            (RevisionSpec(base: .commit(headID), target: .index), .commit(headID), .index),
            (RevisionSpec(base: .commit(headID), target: .workingTree), .commit(headID), .workingTree),
            (RevisionSpec(base: .index, target: .workingTree), .index, .workingTree)
        ]

        var diffs = 0
        for (spec, base, target) in comparisons {
            let comparison = try await GitCLIRevisionProvider().comparison(repositoryURL: repository.url, spec: spec)
            for file in comparison.files {
                let arguments = try file.path == "u[1].swift"
                    ? Command.untrackedArguments(path: file.path)
                    : Command.arguments(base: base, target: target, path: file.path, oldPath: file.old?.path)
                XCTAssertEqual(try git(arguments, in: repository), file.unifiedDiff, "\(spec) \(file.path)")
                diffs += 1
            }
        }

        XCTAssertEqual(diffs, 7)
        let globbed = try Command.arguments(base: .commit(baseID), target: .commit(headID), path: "[id].swift")
        XCTAssertTrue(try git(Array(globbed.dropFirst()), in: repository).contains("i.swift"))
    }

    /// A configured `diff.interHunkContext` would join nearby hunks with the lines between them, which the gutter
    /// would read as changed.
    func testConfiguredInterHunkContextLeavesHunksApart() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("a\nb\nc\nd\ne\n", to: "Value.swift")
        try repository.commit("base")
        try repository.write("A\nb\nc\nd\nE\n", to: "Value.swift")
        try repository.commit("target")
        try repository.git(["config", "diff.interHunkContext", "5"])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )

        let diff = try XCTUnwrap(comparison.files.first?.unifiedDiff)
        let lines = diff.split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.hasPrefix("@@ ") }.count, 2, diff)
        XCTAssertFalse(lines.contains { $0.hasPrefix(" ") }, diff)
    }

    /// `GIT_DIFF_OPTS` overrides `-U0` in git, so the provider leaves it out of git's environment.
    func testGitDiffOptsInTheEnvironmentAddsNoContext() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("a\nb\nc\nd\ne\n", to: "Value.swift")
        try repository.commit("base")
        try repository.write("a\nb\nC\nd\ne\n", to: "Value.swift")
        try repository.commit("target")
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_DIFF_OPTS"] = "--unified=3"

        let comparison = try await GitCLIRevisionProvider(environment: environment).comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )

        let diff = try XCTUnwrap(comparison.files.first?.unifiedDiff)
        let lines = diff.split(separator: "\n")
        let hunks = lines.filter { $0.hasPrefix("@@ ") }
        XCTAssertEqual(hunks.count, 1, diff)
        XCTAssertTrue(hunks.allSatisfy { $0.hasPrefix("@@ -3 +3 @@") }, diff)
        XCTAssertFalse(lines.contains { $0.hasPrefix(" ") }, diff)
    }

    /// Runs the system git in `repository` without FlowDelta's environment, accepting the status 1 of a `--no-index`
    /// diff.
    private func git(_ arguments: [String], in repository: TemporaryGitRepository) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repository.url.path] + arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertLessThanOrEqual(process.terminationStatus, 1, arguments.joined(separator: " "))
        return try XCTUnwrap(String(bytes: data, encoding: .utf8))
    }
}
