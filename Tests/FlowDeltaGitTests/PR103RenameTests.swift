import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #103 for renamed files: a file renamed into a directory of its own old name beside
/// thousands of other changes there keeps its pair within Foundation's limit on arguments, and `renameArguments`
/// keeps its four-argument form.
final class PR103RenameTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// Twenty-four lines that stay, so that git finds a rename.
    private static let body = (1 ... 24).map { "let value\($0) = \($0)\n" }.joined()

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ file: FileComparison) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: file.old?.path ?? file.path, newPath: file.path)
            .map(\.newLines)
    }

    /// The arguments of `Nest.swift` renamed to `Nest.swift/Moved.swift` from commit 1111 to commit 2222.
    private static func nestArguments(changedPaths: [String]) throws -> [String] {
        try Command.renameArguments(
            base: .commit("1111"),
            target: .commit("2222"),
            oldPath: "Nest.swift",
            newPath: "Nest.swift/Moved.swift",
            changedPaths: changedPaths
        )
    }

    /// The arguments leave out at most 256 changed paths one by one, and at most 64 KiB of them. Past either bound
    /// they diff the whole comparison instead, with the same sides and options and no pathspec, so the command stays
    /// short whatever the comparison holds.
    func testARenameBesideTooManyChangedPathsDiffsTheWholeComparison() throws {
        let siblings = (1 ... 257).map { "Nest.swift/f\($0).dat" }
        let whole = ["--no-literal-pathspecs", "-c", "core.precomposeUnicode=true", "diff"] + Command.options
            + ["--find-renames", "1111", "2222", "--"]

        let bounded = try Self.nestArguments(changedPaths: Array(siblings.prefix(256)))
        XCTAssertEqual(bounded.count, whole.count + 2 + 256 + 1)
        XCTAssertEqual(bounded.last, ":(exclude,literal)Nest.swift/Moved.swift/")
        XCTAssertEqual(try Self.nestArguments(changedPaths: siblings), whole)
        let long = (1 ... 2).map { "Nest.swift/\(String(repeating: "x", count: 33000))\($0).dat" }
        XCTAssertEqual(try Self.nestArguments(changedPaths: long), whole)
    }

    /// `Nest.swift` became `Nest.swift/Moved.swift` beside 4,100 new files in that directory, and `baz.swift`, which
    /// is more like the old file, became `Nest.swift/Child.swift`. Leaving each new file out by its own path took an
    /// argument apiece, and Foundation on macOS aborts a process given more than 4,096, the comparison's with it. The
    /// renamed file is now diffed with the whole comparison, which pairs its paths as the comparison did, and keeps
    /// only its own patch: from the provider, and for a host through `patch(in:path:oldPath:)`.
    func testARenameBesideThousandsOfChangedFilesKeepsItsPairWithinTheArgumentLimit() async throws {
        let repository = try TemporaryGitRepository()
        let decoy = Self.body + "let other = 1\n"
        let base = try repository.commitTree([("Nest.swift", Self.body), ("baz.swift", decoy)])
        let siblings = (1 ... 4100).map { (path: "Nest.swift/f\($0).dat", text: "data\n") }
        let extra = "let extra1 = 1\nlet extra2 = 2\nlet extra3 = 3\n"
        let target = try repository.commitTree(
            [("Nest.swift/Moved.swift", Self.body + extra), ("Nest.swift/Child.swift", decoy)] + siblings
        )
        let arguments = try Command.renameArguments(
            base: .commit(base),
            target: .commit(target),
            oldPath: "Nest.swift",
            newPath: "Nest.swift/Moved.swift",
            changedPaths: ["Nest.swift", "Nest.swift/Moved.swift", "baz.swift", "Nest.swift/Child.swift"]
                + siblings.map(\.path)
        )
        XCTAssertLessThan(arguments.count, 100)
        // Running a command past Foundation's limit would abort the tests too.
        guard arguments.count < 4096 else { return }

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        XCTAssertEqual(comparison.files.map(\.path), ["Nest.swift/Child.swift", "Nest.swift/Moved.swift"])
        let moved = try XCTUnwrap(comparison.files.last)
        XCTAssertEqual(moved.old?.path, "Nest.swift")
        XCTAssertEqual(try Self.newLines(moved), [DiffLineSpan(start: 25, count: 3)], moved.unifiedDiff ?? "nil")
        XCTAssertEqual(moved.unifiedDiff?.components(separatedBy: "diff --git ").count, 2)
        let child = try XCTUnwrap(comparison.files.first)
        XCTAssertEqual(child.old?.path, "baz.swift")
        XCTAssertEqual(try Self.newLines(child), [], child.unifiedDiff ?? "nil")
        let output = try repository.git(arguments)
        XCTAssertEqual(
            Command.patch(in: output, path: "Nest.swift/Moved.swift", oldPath: "Nest.swift"),
            moved.unifiedDiff
        )
    }

    /// A host that took `renameArguments` as a function of four arguments, by its four labels or as a callback of
    /// that type, no longer type-checked once the method gained its changed paths. The four-argument method is back,
    /// and forwards to the other with no changed paths.
    func testTheFourArgumentRenameArgumentsServesAsAMethodReference() throws {
        let labeled = Command.renameArguments(base:target:oldPath:newPath:)
        let callback: (Command.Side, Command.Side, String, String) throws -> [String] = Command.renameArguments
        let expected = try Command.renameArguments(
            base: .commit("1111"),
            target: .index,
            oldPath: "Old.swift",
            newPath: "New.swift",
            changedPaths: []
        )
        for function in [labeled, callback] {
            XCTAssertEqual(try function(.commit("1111"), .index, "Old.swift", "New.swift"), expected)
        }
        XCTAssertEqual(
            try Command.renameArguments(
                base: .commit("1111"),
                target: .index,
                oldPath: "Old.swift",
                newPath: "New.swift"
            ),
            expected
        )
    }
}
