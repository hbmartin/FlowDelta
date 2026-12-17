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

    /// The changed paths a rename into a directory of its own old name leaves out are matched under that directory,
    /// kept apart and sorted by their bytes: a name that starts with a combining mark is left out, once though it is
    /// listed twice, and the file's own new path never is.
    func testChangedPathsBesideARenameAreLeftOutByTheirBytes() throws {
        let marked = "Nest.swift/\u{301}x.swift"
        let arguments = try Command.renameArguments(
            base: .commit("1111"),
            target: .commit("2222"),
            oldPath: "Nest.swift",
            newPath: Self.markedMove,
            changedPaths: [marked, "Nest.swift", Self.markedMove, "Nest.swift/b.swift", marked]
        )
        XCTAssertEqual(Array(arguments.suffix(5)), [
            ":(literal)Nest.swift", ":(literal)\(Self.markedMove)", ":(exclude,literal)Nest.swift/b.swift",
            ":(exclude,literal)\(marked)", ":(exclude,literal)\(Self.markedMove)/"
        ])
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
        XCTAssertEqual(Self.bytes(Array(arguments.suffix(3))), Self.bytes(["--", Self.decomposed, Self.precomposed]))

        let deleted = "diff --git a/\(Self.precomposed) b/\(Self.precomposed)\ndeleted file mode 100644\n"
            + "--- a/\(Self.precomposed)\n+++ /dev/null\n@@ -1 +0,0 @@\n-let a = 1\n"
        let added = "diff --git a/\(Self.decomposed) b/\(Self.decomposed)\nnew file mode 100644\n"
            + "--- /dev/null\n+++ b/\(Self.decomposed)\n@@ -0,0 +1 @@\n+let b = 1\n"
        XCTAssertEqual(Array(Command.patch(in: deleted + added, path: Self.decomposed).utf8), Array(added.utf8))
        XCTAssertEqual(Array(Command.patch(in: deleted + added, path: Self.precomposed).utf8), Array(deleted.utf8))
    }
}
