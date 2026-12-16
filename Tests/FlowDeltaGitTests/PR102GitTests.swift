import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #102: a file renamed into a directory of its own old name keeps both of its paths, and
/// the copy of the index is private to its user.
final class PR102GitTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// Twenty-four lines that stay, so that git finds a rename.
    private static let body = (1 ... 24).map { "let value\($0) = \($0)\n" }.joined()

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ diff: String?, oldPath: String, newPath: String) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(diff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: oldPath, newPath: newPath).map(\.newLines)
    }

    /// `Nest.swift` became `Nest.swift/Moved.swift` with a line 25 more, so the old path names the directory that
    /// holds the new one. Leaving out that whole directory would leave out the new path too, and the file would
    /// read as deleted, every line of the new one as changed. The diff keeps both paths and leaves out only the
    /// directory's other changed files: here `Nest.swift/Child.swift`, the old `baz.swift`, which is more like the
    /// old file than the renamed one is, and which git would otherwise pair with it. Staged, committed and in the
    /// working tree, and as a host gets it from `renameArguments` with the comparison's changed paths.
    func testAFileRenamedIntoADirectoryOfItsOwnNameKeepsBothPaths() async throws {
        for decoy in [false, true] {
            let repository = try TemporaryGitRepository()
            try repository.write(Self.body, to: "Nest.swift")
            try repository.write(Self.body + "let other = 1\n", to: "baz.swift")
            try repository.commit("base")
            let base = try repository.objectID("HEAD")
            try repository.remove("Nest.swift")
            let extra = decoy ? "let extra1 = 1\nlet extra2 = 2\nlet extra3 = 3\n" : "let extra = 1\n"
            try repository.write(Self.body + extra, to: "Nest.swift/Moved.swift")
            if decoy {
                try repository.move("baz.swift", to: "Nest.swift/Child.swift")
            }
            try repository.git(["add", "-A"])
            let expected = [DiffLineSpan(start: 25, count: decoy ? 3 : 1)]

            for (target, side) in [(RevisionEndpoint.index, Command.Side.index), (.workingTree, .workingTree)] + [
                (.commit("HEAD"), .commit("HEAD"))
            ] {
                if target == .commit("HEAD") {
                    try repository.commit("target")
                }
                let context = "decoy: \(decoy), target: \(target)"
                let comparison = try await GitCLIRevisionProvider().comparison(
                    repositoryURL: repository.url,
                    spec: RevisionSpec(base: .commit(base), target: target)
                )

                let moved = try XCTUnwrap(comparison.files.first { $0.path == "Nest.swift/Moved.swift" }, context)
                XCTAssertEqual(moved.old?.path, "Nest.swift", context)
                XCTAssertEqual(
                    try Self.newLines(moved.unifiedDiff, oldPath: "Nest.swift", newPath: "Nest.swift/Moved.swift"),
                    expected,
                    "\(context): \(moved.unifiedDiff ?? "nil")"
                )
                var changedPaths = ["Nest.swift", "Nest.swift/Moved.swift"]
                if decoy {
                    let child = try XCTUnwrap(comparison.files.first { $0.path == "Nest.swift/Child.swift" }, context)
                    XCTAssertEqual(child.old?.path, "baz.swift", context)
                    XCTAssertEqual(
                        try UnifiedDiffParser().parse(XCTUnwrap(child.unifiedDiff)).flatMap(\.hunks),
                        [],
                        context
                    )
                    changedPaths += ["baz.swift", "Nest.swift/Child.swift"]
                }
                let output = try repository.git(Command.renameArguments(
                    base: .commit(base),
                    target: side,
                    oldPath: "Nest.swift",
                    newPath: "Nest.swift/Moved.swift",
                    changedPaths: changedPaths
                ))
                XCTAssertEqual(output, moved.unifiedDiff, context)
            }
        }
    }

    /// When one of a renamed file's paths names a directory that holds the other, the arguments leave out the
    /// comparison's other changed paths under that directory, each by its literal path, in place of the whole
    /// directory, in either direction. They still leave out the whole directory of the other name, and changed
    /// paths elsewhere stay out of the list.
    func testARenameIntoADirectoryOfItsOwnNameLeavesOutOnlyTheOtherChangedPathsThere() throws {
        let changedPaths = [
            "Nest.swift", "Nest.swift/Moved.swift", "Nest.swift/Child.swift", "Nest.swift/[a].swift", "baz.swift",
            "Nested.swift/x.swift", "Nest.swift/Child.swift"
        ]
        let options = ["diff"] + Command.options + ["--find-renames", "1111", "2222", "--"]
        XCTAssertEqual(
            try Command.renameArguments(
                base: .commit("1111"),
                target: .commit("2222"),
                oldPath: "Nest.swift",
                newPath: "Nest.swift/Moved.swift",
                changedPaths: changedPaths
            ),
            ["--no-literal-pathspecs"] + options + [
                ":(literal)Nest.swift", ":(literal)Nest.swift/Moved.swift",
                ":(exclude,literal)Nest.swift/Child.swift", ":(exclude,literal)Nest.swift/[a].swift",
                ":(exclude,literal)Nest.swift/Moved.swift/"
            ]
        )
        XCTAssertEqual(
            try Command.renameArguments(
                base: .commit("1111"),
                target: .commit("2222"),
                oldPath: "Nest.swift/Moved.swift",
                newPath: "Nest.swift",
                changedPaths: changedPaths
            ),
            ["--no-literal-pathspecs"] + options + [
                ":(literal)Nest.swift/Moved.swift", ":(literal)Nest.swift",
                ":(exclude,literal)Nest.swift/Moved.swift/",
                ":(exclude,literal)Nest.swift/Child.swift", ":(exclude,literal)Nest.swift/[a].swift"
            ]
        )
        XCTAssertEqual(
            try Command.renameArguments(
                base: .commit("1111"),
                target: .commit("2222"),
                oldPath: "Nest.swift",
                newPath: "Nested.swift/x.swift",
                changedPaths: changedPaths
            ),
            ["--no-literal-pathspecs"] + options + [
                ":(literal)Nest.swift", ":(literal)Nested.swift/x.swift",
                ":(exclude,literal)Nest.swift/", ":(exclude,literal)Nested.swift/x.swift/"
            ]
        )
    }

    /// The copy of the index holds the repository's paths, staged object IDs and file metadata, so its directory is
    /// created at once with mode 0700 and the copy has mode 0600, whatever the umask, as they would be in a shared
    /// temporary directory.
    func testTheIndexCopyIsPrivateToItsUser() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write(Self.body, to: "Value.swift")
        try repository.commit("base")
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil)

        let copy = try await GitIndexCopy.capture(runner: runner, topLevel: repository.url)
        defer { copy.remove() }

        let mode = { (url: URL) in
            try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        XCTAssertEqual(try mode(copy.directory), 0o700)
        XCTAssertEqual(try mode(copy.file), 0o600)
        XCTAssertTrue(copy.directory.lastPathComponent.hasPrefix("FlowDelta-index-"), copy.directory.path)
        XCTAssertEqual(
            copy.directory.deletingLastPathComponent().resolvingSymlinksInPath(),
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        )
    }
}
