import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #103: git compares paths byte for byte, so two names that differ only in their
/// Unicode normalization are two files, and a combining mark after a slash still lies under that directory.
final class PR103UnicodePathTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// Twenty-four lines that stay, so that git finds a rename.
    private static let body = (1 ... 24).map { "let value\($0) = \($0)\n" }.joined()
    /// `é.swift`, its accent precomposed.
    private static let precomposed = "\u{E9}.swift"
    /// `é.swift`, its accent a combining mark after the `e`.
    private static let decomposed = "e\u{301}.swift"
    /// `Nest.swift/Moved.swift` with a combining accent first in its name.
    private static let markedMove = "Nest.swift/\u{301}Moved.swift"

    /// The file of `comparison` at `path`, byte for byte.
    private static func file(_ path: String, in comparison: RevisionComparison) throws -> FileComparison {
        try XCTUnwrap(comparison.files.first { $0.path.utf8.elementsEqual(path.utf8) }, path)
    }

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ file: FileComparison) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: file.old?.path ?? file.path, newPath: file.path)
            .map(\.newLines)
    }

    /// The bytes of each path, which `XCTAssertEqual` compares where it would compare strings canonically.
    private static func bytes(_ paths: [String]) -> [[UInt8]] {
        paths.map { Array($0.utf8) }
    }

    /// A file added at `path`.
    private static func addition(_ path: String) -> GitRawChange {
        GitRawChange(
            oldMode: "000000",
            newMode: "100644",
            oldObjectID: GitRawChange.missingObjectID,
            newObjectID: fakeObjectA,
            oldPath: nil,
            newPath: path
        )
    }

    /// `Nest.swift` became `Nest.swift/\u{301}Moved.swift`, whose name starts with a combining accent. The accent
    /// joins the slash before it into one character, so the new path did not start with `Nest.swift/` as a Swift
    /// string, the whole directory was left out of the file's diff, the new path with it, and the file read as
    /// deleted. Its diff now keeps both paths, as git's prefix of bytes does.
    func testARenameIntoADirectoryUnderANameStartingWithACombiningMarkKeepsBothPaths() async throws {
        let repository = try TemporaryGitRepository()
        let base = try repository.commitTree([("Nest.swift", Self.body)])
        let target = try repository.commitTree([(Self.markedMove, Self.body + "let extra = 1\n")])
        XCTAssertEqual(Command.directoryHoldingRename(oldPath: "Nest.swift", newPath: Self.markedMove), "Nest.swift/")
        XCTAssertEqual(Command.directoryHoldingRename(oldPath: Self.markedMove, newPath: "Nest.swift"), "Nest.swift/")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        let file = try Self.file(Self.markedMove, in: comparison)
        XCTAssertEqual(file.old?.path, "Nest.swift")
        XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 25, count: 1)], file.unifiedDiff ?? "nil")
    }

    /// The changed paths a rename into a directory of its own old name leaves out are matched under that directory
    /// by their bytes. A name that starts with a combining mark is outside ASCII, so since the review of #106 no such
    /// path is named, and the rename diffs the whole comparison, where its own path or one it would leave out has
    /// one.
    func testChangedPathsBesideARenameAreLeftOutByTheirBytes() throws {
        let marked = "Nest.swift/\u{301}x.swift"
        let arguments = { (newPath: String) in
            try Command.renameArguments(
                base: .commit("1111"),
                target: .commit("2222"),
                oldPath: "Nest.swift",
                newPath: newPath,
                changedPaths: [marked, "Nest.swift", newPath, "Nest.swift/b.swift", marked]
            )
        }
        let whole = try ["--no-literal-pathspecs"] + Command.diffArguments(
            base: .commit("1111"),
            target: .commit("2222"),
            paths: []
        )
        XCTAssertEqual(try arguments(Self.markedMove), whole)
        XCTAssertEqual(try arguments("Nest.swift/Moved.swift"), whole)
    }

    /// The comparison's changes beside a rename are noted by their bytes: the decomposed sibling of the renamed
    /// file's precomposed new path is another file, and so is a name that starts with a combining mark.
    func testTheChangesBesideARenameAreNotedByTheirBytes() {
        let renamed = "Nest.swift/" + Self.precomposed
        let sibling = "Nest.swift/" + Self.decomposed
        let marked = "Nest.swift/\u{301}x.swift"
        let rename = GitRawChange(
            oldMode: "100644",
            newMode: "100644",
            oldObjectID: fakeObjectA,
            newObjectID: fakeObjectB,
            oldPath: "Nest.swift",
            newPath: renamed
        )

        let changes = GitRawDiff.notingChangedPathsBesideRenames(in: [
            rename, Self.addition(marked), Self.addition(sibling), Self.addition(marked)
        ])

        XCTAssertEqual(Self.bytes(changes[0].changedPathsBesideRename), Self.bytes([sibling, marked]))
    }

    /// A file renamed from its precomposed name to its decomposed one is renamed, to git, and its diff names both
    /// paths. From the patches of both names, each keeps its own.
    func testNamesThatDifferOnlyInNormalizationAreTwoPaths() throws {
        let rename = GitRawChange(
            oldMode: "100644",
            newMode: "100644",
            oldObjectID: fakeObjectA,
            newObjectID: fakeObjectB,
            oldPath: Self.precomposed,
            newPath: Self.decomposed
        )
        XCTAssertEqual(Self.bytes(rename.renamedPaths.map { [$0.old, $0.new] } ?? []), Self.bytes([
            Self.precomposed, Self.decomposed
        ]))
        XCTAssertEqual(Self.bytes(rename.pathArguments), Self.bytes([Self.decomposed, Self.precomposed]))
        let arguments = try Command.arguments(
            base: .commit("1111"),
            target: .commit("2222"),
            path: Self.decomposed,
            oldPath: Self.precomposed
        )
        // Neither path is ASCII, so the arguments diff the whole comparison.
        XCTAssertEqual(arguments.last, "--")

        let deleted = "diff --git a/\(Self.precomposed) b/\(Self.precomposed)\ndeleted file mode 100644\n"
            + "--- a/\(Self.precomposed)\n+++ /dev/null\n@@ -1 +0,0 @@\n-let a = 1\n"
        let added = "diff --git a/\(Self.decomposed) b/\(Self.decomposed)\nnew file mode 100644\n"
            + "--- /dev/null\n+++ b/\(Self.decomposed)\n@@ -0,0 +1 @@\n+let b = 1\n"
        XCTAssertEqual(Array(Command.patch(in: deleted + added, path: Self.decomposed).utf8), Array(added.utf8))
        XCTAssertEqual(Array(Command.patch(in: deleted + added, path: Self.precomposed).utf8), Array(deleted.utf8))
    }

    /// `Nest.swift` became `Nest.swift/é.swift`, precomposed, beside a decomposed `Nest.swift/é.swift` that the
    /// comparison found renamed from `baz.swift`, and that is more like the old `Nest.swift` than the renamed file
    /// is. Foundation on macOS decomposes every argument it passes and git precomposes it again, so the pathspec
    /// that left out the sibling left out the renamed file instead, and git paired `Nest.swift` with the sibling. A
    /// path outside ASCII never reaches git as an argument now, so such a rename is diffed with the whole
    /// comparison, which pairs it as the comparison did, from the provider and for a host.
    func testARenameBesideASiblingThatDiffersOnlyInNormalizationPairsAsTheComparisonDid() async throws {
        let repository = try TemporaryGitRepository()
        let renamed = "Nest.swift/" + Self.precomposed
        let sibling = "Nest.swift/" + Self.decomposed
        let decoy = Self.body.replacingOccurrences(of: "value1 = 1\n", with: "value1 = 100\n")
        let base = try repository.commitTree([("Nest.swift", Self.body), ("baz.swift", decoy)])
        let extra = "let extra1 = 1\nlet extra2 = 2\nlet extra3 = 3\n"
        let target = try repository.commitTree([(renamed, Self.body + extra), (sibling, decoy)])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        let file = try Self.file(renamed, in: comparison)
        XCTAssertEqual(file.old?.path, "Nest.swift")
        XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 25, count: 3)], file.unifiedDiff ?? "nil")
        let moved = try Self.file(sibling, in: comparison)
        XCTAssertEqual(moved.old?.path, "baz.swift")
        XCTAssertEqual(try Self.newLines(moved), [], moved.unifiedDiff ?? "nil")
        let output = try repository.git(Command.renameArguments(
            base: .commit(base),
            target: .commit(target),
            oldPath: "Nest.swift",
            newPath: renamed,
            changedPaths: ["Nest.swift", renamed, "baz.swift", sibling]
        ))
        XCTAssertEqual(Command.patch(in: output, path: renamed, oldPath: "Nest.swift"), file.unifiedDiff)
    }

    /// A file renamed from its precomposed name to its decomposed one, and back, is one rename to git. On macOS both
    /// pathspecs reached git as the precomposed name, so the file read as deleted, or as new. Its diff is now the
    /// rename's.
    func testAFileRenamedToItsOtherNormalizationIsOneRename() async throws {
        for (old, new) in [(Self.precomposed, Self.decomposed), (Self.decomposed, Self.precomposed)] {
            let repository = try TemporaryGitRepository()
            let base = try repository.commitTree([(old, Self.body)])
            let target = try repository.commitTree([(new, Self.body + "let extra = 1\n")])

            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: .commit(target))
            )

            XCTAssertEqual(comparison.files.count, 1)
            let file = try Self.file(new, in: comparison)
            XCTAssertEqual(file.old.map { Array($0.path.utf8) }, Array(old.utf8))
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 25, count: 1)], file.unifiedDiff ?? "nil")
        }
    }

    /// A rename whose arguments would name a path outside ASCII, its own or one beside it that it leaves out, diffs
    /// the whole comparison, precomposed or not, while one whose paths are all ASCII names them.
    func testARenameNamingAPathOutsideASCIIDiffsTheWholeComparison() throws {
        let whole = try ["--no-literal-pathspecs"] + Command.diffArguments(
            base: .commit("1111"),
            target: .commit("2222"),
            paths: []
        )
        let arguments = { (old: String, new: String, changed: [String]) in
            try Command.renameArguments(
                base: .commit("1111"),
                target: .commit("2222"),
                oldPath: old,
                newPath: new,
                changedPaths: changed
            )
        }
        let renamed = "Nest.swift/" + Self.precomposed
        XCTAssertEqual(try arguments(Self.decomposed, "New.swift", []), whole)
        XCTAssertEqual(try arguments("Old.swift", "Nest/" + Self.decomposed, []), whole)
        XCTAssertEqual(try arguments("Nest.swift", renamed, ["Nest.swift/" + Self.decomposed]), whole)
        XCTAssertEqual(try arguments("Nest.swift", "Nest.swift/A.swift", ["Nest.swift/" + Self.precomposed]), whole)
        XCTAssertEqual(try arguments("Nest.swift", renamed, ["Other/" + Self.decomposed]), whole)
        XCTAssertEqual(try arguments("Old.swift", "Nest/" + Self.precomposed, []), whole)
        XCTAssertEqual(
            try Array(arguments("Nest.swift", "Nest.swift/A.swift", ["Other/" + Self.decomposed]).suffix(3)),
            [
                ":(literal)Nest.swift", ":(literal)Nest.swift/A.swift", ":(exclude,literal)Nest.swift/A.swift/"
            ]
        )
    }

    /// A repository whose `core.precomposeUnicode` is off, as one made elsewhere is, got git's own reading of each
    /// path argument on macOS, where Foundation decomposes it: a file named with a precomposed accent then matched
    /// none, and its diff was empty. No path outside ASCII reaches git as an argument now: each such file takes its
    /// patch from the whole comparison's diff.
    func testAPrecomposedNameIsDiffedWhereTheRepositoryDoesNotPrecomposeArguments() async throws {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "core.precomposeUnicode", "false"])
        let base = try repository.commitTree([(Self.precomposed, Self.body), ("Old.swift", Self.body)])
        let renamed = "Nest/" + Self.precomposed
        let target = try repository.commitTree([
            (Self.precomposed, Self.body + "let extra = 1\n"), (renamed, Self.body + "let extra = 2\n")
        ])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        for path in [Self.precomposed, renamed] {
            let file = try Self.file(path, in: comparison)
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 25, count: 1)], file.unifiedDiff ?? "nil")
        }
        XCTAssertEqual(try Self.file(renamed, in: comparison).old?.path, "Old.swift")
    }
}
