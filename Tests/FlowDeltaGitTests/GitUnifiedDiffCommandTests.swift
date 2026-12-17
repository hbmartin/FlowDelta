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
        "--literal-pathspecs", "diff", "-U0", "--inter-hunk-context=0", "--no-color", "--src-prefix=a/",
        "--dst-prefix=b/", "--no-ext-diff", "--no-textconv"
    ]
    /// The options of a diff that names paths, which has git on macOS compose the accents Foundation decomposes.
    private var pathOptions: [String] {
        ["--literal-pathspecs", "-c", "core.precomposeUnicode=true"] + options.dropFirst()
    }

    func testEachPairRevisionSpecAllowsHasItsGitDiffCommand() throws {
        XCTAssertEqual(
            try Command.arguments(base: .commit(base), target: .commit(target), path: "Value.swift"),
            pathOptions + ["--find-renames", base, target, "--", "Value.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .commit(base), target: .index, path: "Value.swift"),
            pathOptions + ["--find-renames", "--cached", base, "--", "Value.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .commit(base), target: .workingTree, path: "Value.swift"),
            pathOptions + ["--find-renames", base, "--", "Value.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .index, target: .workingTree, path: "Value.swift"),
            pathOptions + ["--find-renames", "--", "Value.swift"]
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
            pathOptions + ["--find-renames", base, target, "--", "New.swift", "Old.swift"]
        )
        XCTAssertEqual(
            try Command.arguments(base: .index, target: .workingTree, path: "Same.swift", oldPath: "Same.swift"),
            pathOptions + ["--find-renames", "--", "Same.swift"]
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
            [
                "-U0", "--inter-hunk-context=0", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", "--no-ext-diff",
                "--no-textconv"
            ]
        )
    }

    /// Two texts git cannot compare itself are written as `a/<path>` and `b/<path>` and compared there.
    func testTwoTextsAreComparedUnderTheirSidesDirectories() {
        XCTAssertEqual(
            Command.textArguments(path: "Sources/Value.swift"),
            options + ["--no-index", "--no-prefix", "--", "a/Sources/Value.swift", "b/Sources/Value.swift"]
        )
        let paths = Command.textPaths(path: "Sources/Value.swift")
        XCTAssertEqual(paths.old, "a/Sources/Value.swift")
        XCTAssertEqual(paths.new, "b/Sources/Value.swift")
    }

    /// After `git rm --cached` the commit's blob and the file on disk are compared directly; a host that writes the
    /// two texts where `textPaths(path:)` says and runs `textArguments(path:)` there gets the provider's diff.
    func testTheTextCommandPrintsTheProvidersDiffOfAFileTheIndexNoLongerTracks() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("a\nb\nc\n", to: "Sources/Value.swift")
        try repository.commit("base")
        try repository.git(["rm", "-q", "--cached", "Sources/Value.swift"])
        try repository.write("a\nB\nc\nd\n", to: "Sources/Value.swift")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        )
        let file = try XCTUnwrap(comparison.files.first)
        XCTAssertEqual(comparison.files.count, 1)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaGitTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = Command.textPaths(path: file.path)
        for (path, text) in [(paths.old, file.old?.text), (paths.new, file.new?.text)] {
            let url = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(XCTUnwrap(text).utf8).write(to: url)
        }
        let diff = try git(Command.textArguments(path: file.path), at: directory)
        XCTAssertEqual(diff, file.unifiedDiff)
        XCTAssertTrue(diff.hasPrefix("diff --git a/Sources/Value.swift b/Sources/Value.swift\n"), diff)
    }

    /// A pathspec names the files under a directory of the same name too, so when a file and a directory trade
    /// places, git prints both patches for either path. Each file keeps its own patch, and a host's command output
    /// reads the same through `patch(in:path:oldPath:)`.
    func testAFileReplacedByADirectoryKeepsOnlyItsOwnPatch() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("let a = 1\nlet b = 2\n", to: "Value.swift")
        try repository.commit("file")
        try repository.remove("Value.swift")
        try repository.write("struct Child {}\n", to: "Value.swift/Child.swift")
        try repository.commit("directory")
        try repository.remove("Value.swift")
        try repository.write("let c = 3\n", to: "Value.swift")
        try repository.commit("file again")
        let revisions = try ["HEAD~2", "HEAD~1", "HEAD"].map(repository.objectID)

        for (base, target) in [(revisions[0], revisions[1]), (revisions[1], revisions[2])] {
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                base: base,
                target: target
            )
            XCTAssertEqual(comparison.files.map(\.path), ["Value.swift", "Value.swift/Child.swift"])
            for file in comparison.files {
                let diff = try XCTUnwrap(file.unifiedDiff)
                XCTAssertEqual(diff.components(separatedBy: "diff --git ").count, 2, diff)
                XCTAssertTrue(diff.hasPrefix("diff --git a/\(file.path) b/\(file.path)\n"), diff)
                let output = try git(
                    Command.arguments(base: .commit(base), target: .commit(target), path: file.path),
                    in: repository
                )
                XCTAssertEqual(Command.patch(in: output, path: file.path), diff)
                let hunks = try UnifiedDiffParser().parse(diff).flatMap(\.hunks)
                XCTAssertEqual(hunks.count, 1, diff)
            }
            let value = try XCTUnwrap(comparison.files.first)
            XCTAssertFalse(try XCTUnwrap(value.unifiedDiff).contains("Child"), "\(base)..\(target)")
        }
    }

    /// A repository that sets `diff.mnemonicPrefix` or `diff.noprefix` still gets `a/` and `b/` prefixes, which the
    /// patch headers are read by.
    func testConfiguredPrefixesLeaveThePatchHeadersAlone() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("a\n", to: "a/Value.swift")
        try repository.commit("base")
        try repository.write("b\n", to: "a/Value.swift")
        try repository.write("new\n", to: "New.swift")
        for (key, value) in [("diff.mnemonicPrefix", "true"), ("diff.noprefix", "true")] {
            try repository.git(["config", key, value])
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
            )
            XCTAssertEqual(comparison.files.map(\.path), ["New.swift", "a/Value.swift"])
            for file in comparison.files {
                let diff = try XCTUnwrap(file.unifiedDiff)
                XCTAssertTrue(diff.contains("\n+++ b/\(file.path)\n"), "\(key): \(diff)")
                let patches = try UnifiedDiffParser().parse(diff)
                XCTAssertEqual(patches.map(\.newPath), [file.path], key)
            }
            try repository.git(["config", "--unset", key])
        }
    }

    /// Patches whose headers git quotes, and patches without hunks, are read by their paths too.
    func testThePatchOfAFileIsFoundByItsQuotedOrHunklessHeaders() {
        let output = """
        diff --git "a/Na\\303\\257ve.swift" "b/Na\\303\\257ve.swift"
        deleted file mode 100644
        index 1111111..0000000
        --- "a/Na\\303\\257ve.swift"
        +++ /dev/null
        @@ -1 +0,0 @@
        -let a = 1
        diff --git "a/Na\\303\\257ve.swift/Child \\"1\\".swift" "b/Na\\303\\257ve.swift/Child \\"1\\".swift"
        new file mode 100644
        index 0000000..2222222
        --- /dev/null
        +++ "b/Na\\303\\257ve.swift/Child \\"1\\".swift"\t
        @@ -0,0 +1 @@
        +let b = 2
        diff --git a/Na\u{EF}ve.swift/Empty Space.swift b/Na\u{EF}ve.swift/Empty Space.swift
        new file mode 100644
        index 0000000..e69de29

        """
        let sections = output.components(separatedBy: "diff --git ").dropFirst().map { "diff --git " + $0 }
        XCTAssertEqual(Command.patch(in: output, path: "Na\u{EF}ve.swift"), sections[0])
        XCTAssertEqual(Command.patch(in: output, path: "Na\u{EF}ve.swift/Child \"1\".swift"), sections[1])
        XCTAssertEqual(Command.patch(in: output, path: "Na\u{EF}ve.swift/Empty Space.swift"), sections[2])
        XCTAssertEqual(Command.patch(in: output, path: "Other.swift"), output, "No patch names it, so all stay")
        XCTAssertEqual(Command.patch(in: sections[0], path: "Other.swift"), sections[0])
        XCTAssertEqual(Command.patch(in: "", path: "Value.swift"), "")

        let renamed = """
        diff --git a/Old.swift b/New.swift
        similarity index 100%
        rename from Old.swift
        rename to New.swift
        diff --git a/New.swift/Child.swift b/New.swift/Child.swift
        new file mode 100644
        index 0000000..2222222
        --- /dev/null
        +++ b/New.swift/Child.swift
        @@ -0,0 +1 @@
        +let b = 2

        """
        let renames = renamed.components(separatedBy: "diff --git ").dropFirst().map { "diff --git " + $0 }
        XCTAssertEqual(Command.patch(in: renamed, path: "New.swift", oldPath: "Old.swift"), renames[0])
    }

    /// Run in the top level by a git without FlowDelta's environment, the commands print the provider's diffs for every
    /// pair, a renamed file, whose arguments leave out the directories of its names, and an untracked one;
    /// `--literal-pathspecs` keeps `[id].swift` from matching `i.swift`.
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
                if let old = file.old?.path, old != file.path {
                    let arguments = try Command.renameArguments(
                        base: base,
                        target: target,
                        oldPath: old,
                        newPath: file.path
                    )
                    XCTAssertEqual(try git(arguments, in: repository), file.unifiedDiff, "\(spec) \(file.path)")
                    diffs += 1
                    continue
                }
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
        try git(arguments, at: repository.url)
    }

    /// Runs the system git in `directory` without FlowDelta's environment, accepting the status 1 of a `--no-index`
    /// diff.
    private func git(_ arguments: [String], at directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertLessThanOrEqual(process.terminationStatus, 1, arguments.joined(separator: " "))
        return try XCTUnwrap(String(bytes: data, encoding: .utf8))
    }
}
