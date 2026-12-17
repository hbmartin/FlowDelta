import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #106 for files whose patch comes from the whole comparison's diff: each file's patch
/// is taken from that diff's bytes before it is decoded, and one comparison runs that diff once, however many files
/// need it.
final class PR106WholeDiffTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// Twenty-four lines that stay, so that git finds a rename.
    private static let body = (1 ... 24).map { "let value\($0) = \($0)\n" }.joined()
    /// Three lines a renamed file gains.
    private static let extra = "let extra1 = 1\nlet extra2 = 2\nlet extra3 = 3\n"

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ file: FileComparison) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: file.old?.path ?? file.path, newPath: file.path)
            .map(\.newLines)
    }

    /// The file of `comparison` at `path`.
    private static func file(_ path: String, in comparison: RevisionComparison) throws -> FileComparison {
        try XCTUnwrap(comparison.files.first { $0.path == path }, path)
    }

    /// The files of `directory` renamed into it from `directory` itself, and 257 new files beside it, more than a
    /// rename's diff leaves out one by one.
    private static func nest(_ directory: String) -> (base: (String, Data), target: [(String, Data)]) {
        let siblings = (1 ... 257).map { ("\(directory)/f\($0).dat", Data("data\n".utf8)) }
        return ((directory, Data(body.utf8)), [("\(directory)/Moved.swift", Data((body + extra).utf8))] + siblings)
    }

    /// `Nest.swift` became `Nest.swift/Moved.swift` beside 257 new files there, so its diff is the whole
    /// comparison's, which also held an unrelated `legacy.txt` in Latin-1. The whole output was decoded as UTF-8
    /// before the file's own patch was kept, and the comparison failed. The file's patch is now kept from the
    /// output's bytes, and only it is decoded.
    func testARenameDiffedWithTheWholeComparisonIgnoresAnotherFileThatIsNotUTF8() async throws {
        let repository = try TemporaryGitRepository()
        let nest = Self.nest("Nest.swift")
        // `café` and `cafés` in Latin-1.
        let legacy = (base: Data([0x63, 0x61, 0x66, 0xE9, 0x0A]), target: Data([0x63, 0x61, 0x66, 0xE9, 0x73, 0x0A]))
        let base = try repository.commitTree(contents: [nest.base, ("legacy.txt", legacy.base)])
        let target = try repository.commitTree(contents: nest.target + [("legacy.txt", legacy.target)])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        XCTAssertEqual(comparison.files.map(\.path), ["Nest.swift/Moved.swift"])
        let moved = try Self.file("Nest.swift/Moved.swift", in: comparison)
        XCTAssertEqual(moved.old?.path, "Nest.swift")
        XCTAssertEqual(try Self.newLines(moved), [DiffLineSpan(start: 25, count: 3)], moved.unifiedDiff ?? "nil")
        XCTAssertEqual(moved.unifiedDiff?.components(separatedBy: "diff --git ").count, 2)
    }

    /// A host that runs the whole comparison's diff gets its output as bytes, and keeps a file's patch from them, as
    /// the provider does, without decoding another file's patch.
    func testAPatchIsKeptFromTheBytesOfTheWholeComparison() {
        let other = Data("diff --git a/legacy.txt b/legacy.txt\n--- a/legacy.txt\n+++ b/legacy.txt\n".utf8)
            + Data("@@ -1 +1 @@\n-caf".utf8)
            + Data([0xE9, 0x0A]) + Data("+caf".utf8) + Data([0xE9, 0x73, 0x0A])
        let own = "diff --git a/Nest.swift b/Nest.swift/Moved.swift\nsimilarity index 88%\nrename from Nest.swift\n"
            + "rename to Nest.swift/Moved.swift\n--- a/Nest.swift\n+++ b/Nest.swift/Moved.swift\n@@ -24,0 +25 @@\n"
            + "+let extra = 1\n"
        let added = "diff --git \"a/\\303\\251.swift\" \"b/\\303\\251.swift\"\nnew file mode 100644\n"
            + "--- /dev/null\n+++ \"b/\\303\\251.swift\"\n@@ -0,0 +1 @@\n+let a = 1\n"
        let output = other + Data(own.utf8) + Data(added.utf8)

        XCTAssertEqual(
            Command.patch(in: output, path: "Nest.swift/Moved.swift", oldPath: "Nest.swift"),
            Data(own.utf8)
        )
        XCTAssertEqual(Command.patch(in: output, path: "\u{E9}.swift"), Data(added.utf8))
        XCTAssertEqual(Command.patch(in: output, path: "legacy.txt"), other)
        XCTAssertEqual(Command.patch(in: output, path: "Missing.swift"), output)
    }

    /// A git that runs `/usr/bin/git` and notes the arguments of each of its runs, a line apiece, in `log`.
    private static func git(noting log: URL, in repository: TemporaryGitRepository) throws -> URL {
        try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exec /usr/bin/git "$@"
        """)
    }

    /// Two files renamed into directories of their own old names, each beside 257 new files, ran the whole
    /// comparison's diff once apiece, and held each output whole while its file's patch was kept. The comparison now
    /// runs that diff once, and each file keeps its own patch from it.
    func testRenamesDiffedWithTheWholeComparisonShareOneDiff() async throws {
        let repository = try TemporaryGitRepository()
        let first = Self.nest("First.swift")
        let second = Self.nest("Second.swift")
        let base = try repository.commitTree(contents: [first.base, second.base])
        let target = try repository.commitTree(contents: first.target + second.target)
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        let executable = try Self.git(noting: log, in: repository)
        let provider = GitCLIRevisionProvider(executableURL: executable, environment: nil)

        let comparison = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        XCTAssertEqual(comparison.files.map(\.path), ["First.swift/Moved.swift", "Second.swift/Moved.swift"])
        for file in comparison.files {
            XCTAssertEqual(file.old.map { $0.path + "/Moved.swift" }, file.path)
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 25, count: 3)], file.unifiedDiff ?? "nil")
            XCTAssertEqual(file.unifiedDiff?.components(separatedBy: "diff --git ").count, 2)
        }
        let diffs = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains(" -U0 ") }
        XCTAssertEqual(diffs.count, 1, diffs.joined(separator: "\n"))
        XCTAssertEqual(diffs.first?.hasSuffix(" \(base) \(target) --"), true, diffs.joined(separator: "\n"))
    }
}
