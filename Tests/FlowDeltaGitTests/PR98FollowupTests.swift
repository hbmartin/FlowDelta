import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #98: a renamed file's diff names its two paths as literal pathspecs and leaves out
/// any directory of either name, so no path is read as a revision and git keeps the comparison's pairing.
final class PR98FollowupTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// Twelve lines that stay, so that git finds a rename.
    private static let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ diff: String?, oldPath: String, newPath: String) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(diff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: oldPath, newPath: newPath).map(\.newLines)
    }

    /// `Old.swift` became `New..swift` in a repository that also has a file `New` and a branch `swift`. Named as
    /// `<commit>:New..swift`, the file would read as the range from the blob `<commit>:New` to `swift`, and git
    /// would exit with status 129. The diff names the file by its paths instead, staged, committed and in the working
    /// tree.
    func testARenamedFileWhosePathReadsAsARevisionRangeIsDiffed() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write(Self.body, to: "Old.swift")
        try repository.write("not a source file\n", to: "New")
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.git(["branch", "swift"])
        try repository.git(["mv", "Old.swift", "New..swift"])
        try repository.write(Self.body + "let extra = 1\n", to: "New..swift")

        for target in [RevisionEndpoint.workingTree, .index, .commit("HEAD")] {
            if target == .index {
                try repository.git(["add", "-A"])
            } else if target == .commit("HEAD") {
                try repository.commit("target")
            }
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: target)
            )
            let pairs = comparison.files.map { [$0.old?.path, $0.new?.path] }
            XCTAssertEqual(pairs, [["Old.swift", "New..swift"]], "\(target)")
            let diff = try XCTUnwrap(comparison.files.first?.unifiedDiff)
            XCTAssertEqual(
                try Self.newLines(diff, oldPath: "Old.swift", newPath: "New..swift"),
                [DiffLineSpan(start: 13, count: 1)],
                "\(target): \(diff)"
            )
        }
    }

    /// `foo.swift` became `bar.swift`, staged and then edited on disk, and a directory `foo.swift` took its place,
    /// whose `Child.swift` is the old `baz.swift`. Given only the two paths, git also sees `foo.swift/Child.swift`,
    /// closer to the old file, and pairs it instead, so `bar.swift` would read as new. Leaving out the directories
    /// of either name keeps the comparison's pairing in the working tree too.
    func testARenamedFileKeepsTheComparisonsPairingInTheWorkingTree() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write(Self.body, to: "foo.swift")
        try repository.write(Self.body + "let other = 1\n", to: "baz.swift")
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.remove("foo.swift")
        try repository.remove("baz.swift")
        try repository.write(Self.body + "let extra1 = 0\nlet extra2 = 0\n", to: "bar.swift")
        try repository.write(Self.body + "let other = 1\n", to: "foo.swift/Child.swift")
        try repository.git(["add", "-A"])
        try repository.write(Self.body + "let extra1 = 0\nlet extra2 = 0\nlet extra3 = 0\n", to: "bar.swift")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .workingTree)
        )

        let renamed = try XCTUnwrap(comparison.files.first { $0.new?.path == "bar.swift" })
        XCTAssertEqual(renamed.old?.path, "foo.swift")
        XCTAssertEqual(
            try Self.newLines(renamed.unifiedDiff, oldPath: "foo.swift", newPath: "bar.swift"),
            [DiffLineSpan(start: 13, count: 3)],
            renamed.unifiedDiff ?? "nil"
        )
    }

    /// A renamed file's pathspecs are literal, so each names only its own path: a glob, a pathspec magic, a leading
    /// `-` or a space in a name never selects another file, such as `oX.swift` for `o*.swift`, and git prints the
    /// rename alone, between commits, from a commit to the index and to the working tree.
    func testARenamedFilesPathspecsNameOnlyItsTwoPaths() async throws {
        let renames = [
            ("o*.swift", "n*.swift"),
            ("o?.swift", "n?.swift"),
            ("[id].swift", "[nd].swift"),
            (":x.swift", "a:b.swift"),
            ("-o.swift", "-n.swift"),
            ("old name.swift", "new name.swift"),
            ("p)q,r.swift", ":!s^t.swift"),
            ("d */o.swift", "d */n.swift")
        ]
        let decoys = ["oX.swift", "nY.swift", "i.swift", "d x/o.swift", "s^t.swift"]
        let repository = try TemporaryGitRepository()
        for (old, _) in renames {
            try repository.write(Self.body + "// \(old)\n", to: old)
        }
        for decoy in decoys {
            try repository.write(Self.body + "// \(decoy)\n", to: decoy)
        }
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        for (old, new) in renames {
            try repository.move(old, to: new)
            try repository.write(Self.body + "// \(old)\nlet extra = 1\n", to: new)
        }
        for decoy in decoys {
            try repository.write(Self.body + "// changed\n", to: decoy)
        }
        try repository.git(["add", "-A"])

        for (target, side) in [(RevisionEndpoint.workingTree, Command.Side.workingTree), (.index, .index)] + [
            (.commit("HEAD"), .commit("HEAD"))
        ] {
            if target == .commit("HEAD") {
                try repository.commit("target")
            }
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: target)
            )
            for (old, new) in renames {
                let file = try XCTUnwrap(comparison.files.first { $0.new?.path == new }, "\(target) \(new)")
                XCTAssertEqual(file.old?.path, old, "\(target)")
                XCTAssertEqual(
                    try Self.newLines(file.unifiedDiff, oldPath: old, newPath: new),
                    [DiffLineSpan(start: 14, count: 1)],
                    "\(target): \(file.unifiedDiff ?? "nil")"
                )
                let output = try repository.git(
                    Command.renameArguments(base: .commit(base), target: side, oldPath: old, newPath: new)
                )
                XCTAssertEqual(
                    output.components(separatedBy: "\n").filter { $0.hasPrefix("diff --git ") }.count,
                    1,
                    "\(target): \(output)"
                )
            }
        }
    }
}
