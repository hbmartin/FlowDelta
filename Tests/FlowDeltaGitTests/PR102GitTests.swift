import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #102: a file renamed into a directory of its own old name keeps both of its paths, the
/// copy of the index is private to its user, and the copy of a split index needs no shared index, which git can
/// remove while the comparison runs.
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
        let options = ["-c", "core.precomposeUnicode=true", "diff"] + Command.options
            + ["--find-renames", "1111", "2222", "--"]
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

    /// A git that runs `/usr/bin/git` and, once the comparison has listed its changes with `diff --raw`, runs
    /// `change` in the repository against its own index, as another process staging files at that moment would.
    private static func git(changingTheIndexAfterDiscovery change: String, in repository: TemporaryGitRepository)
        throws -> URL
    {
        let marker = repository.url.appendingPathComponent(".git/flowdelta-changed").path
        return try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        /usr/bin/git "$@"
        status=$?
        case " $* " in
        *" --raw "*)
            if mkdir '\(marker)' 2>/dev/null; then
                unset GIT_INDEX_FILE
                cd '\(repository.url.path)' && \(change) >&2 || exit 99
            fi
            ;;
        esac
        exit $status
        """)
    }

    /// The `sharedindex.<hash>` files in a directory.
    private static func sharedIndexes(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("sharedindex.") }
            .sorted()
    }

    /// With `core.splitIndex`, the index names a shared index in the git directory, and with
    /// `splitIndex.sharedIndexExpire=now`, git removes every other shared index as soon as it writes a new one. A
    /// file restaged after the comparison listed its changes, with a new shared index, removes the one the copy of the
    /// index named, so every later read of the copy failed with status 128. The copy is flattened when it is taken,
    /// so it names no shared index, and git never writes it again, so it never names a new one either: from a commit
    /// to the index, and from the index to the working tree, where git would rewrite the copy to refresh it, split
    /// it, and remove the repository's own shared index with the others. Each patch is the one between the snapshots
    /// it read, and the repository's index is still whole afterwards.
    func testASplitIndexCopyOutlivesItsSharedIndex() async throws {
        let restage = "/usr/bin/git -c splitIndex.maxPercentChange=0 add Edited.swift"
        for (target, change) in [
            (RevisionEndpoint.index, "printf 'let later = 1\\n' >> Edited.swift && \(restage)"),
            (.workingTree, restage)
        ] {
            let repository = try TemporaryGitRepository()
            try repository.git(["config", "core.splitIndex", "true"])
            try repository.git(["config", "splitIndex.sharedIndexExpire", "now"])
            let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()
            try repository.write(body, to: "Old.swift")
            try repository.write(body.replacingOccurrences(of: "value", with: "edited"), to: "Edited.swift")
            try repository.write(body.replacingOccurrences(of: "value", with: "other"), to: "Other.swift")
            try repository.commit("base")
            try repository.git(["mv", "Old.swift", "New.swift"])
            try repository.write(body + "let extra1 = 1\nlet extra2 = 2\n", to: "New.swift")
            let edited = body.replacingOccurrences(of: "value", with: "edited") + "let more = 1\n"
            try repository.write(edited, to: "Edited.swift")
            try repository.git(["add", "-A"])
            if target == .workingTree {
                try repository.write(edited + "let most = 1\n", to: "Edited.swift")
            }
            // Written again, the same text is a new file to git, which a diff of the working tree refreshes.
            try repository.write(body.replacingOccurrences(of: "value", with: "other"), to: "Other.swift")
            let shared = try Self.sharedIndexes(in: repository.url.appendingPathComponent(".git"))
            XCTAssertEqual(shared.count, 1, "The index is split")
            let provider = try GitCLIRevisionProvider(
                executableURL: Self.git(changingTheIndexAfterDiscovery: change, in: repository),
                environment: nil
            )

            let comparison = try await provider.comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: target == .index ? .commit("HEAD") : .index, target: target)
            )

            let expected: [String: DiffLineSpan] = target == .index
                ? ["New.swift": DiffLineSpan(start: 13, count: 2), "Edited.swift": DiffLineSpan(start: 13, count: 1)]
                : ["Edited.swift": DiffLineSpan(start: 14, count: 1)]
            XCTAssertEqual(Set(comparison.files.map(\.path)), Set(expected.keys), "\(target)")
            for file in comparison.files {
                let spans = try Self.newLines(file.unifiedDiff, oldPath: file.old?.path ?? "", newPath: file.path)
                XCTAssertEqual(spans, expected[file.path].map { [$0] }, "\(target): \(file.unifiedDiff ?? "nil")")
            }
            XCTAssertNotEqual(
                try Self.sharedIndexes(in: repository.url.appendingPathComponent(".git")),
                shared,
                "\(target): the restage wrote a new shared index"
            )
            XCTAssertNoThrow(try repository.git(["status", "--porcelain"]), "\(target)")
        }
    }

    /// An index that `GIT_INDEX_FILE` names outside the git directory, with its shared index beside it, as another
    /// repository's own index has, is one git 2.34 and later reads. Its copy, in a directory of its own, had no
    /// shared index beside it and could not be read at all. Its shared index is now found where git finds it, and
    /// flattened into the copy.
    func testAnAlternateSplitIndexWithItsSharedIndexBesideItIsCopied() async throws {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "core.splitIndex", "true"])
        let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()
        try repository.write(body, to: "Value.swift")
        try repository.commit("base")
        try repository.write(body + "let staged = 1\n", to: "Value.swift")
        try repository.git(["add", "Value.swift"])
        let gitDirectory = repository.url.appendingPathComponent(".git", isDirectory: true)
        let alternate = gitDirectory.appendingPathComponent("alternate", isDirectory: true)
        try FileManager.default.createDirectory(at: alternate, withIntermediateDirectories: false)
        for name in try ["index"] + Self.sharedIndexes(in: gitDirectory) {
            try FileManager.default.moveItem(
                at: gitDirectory.appendingPathComponent(name),
                to: alternate.appendingPathComponent(name)
            )
        }
        XCTAssertEqual(try Self.sharedIndexes(in: alternate).count, 1, "The index is split")
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_INDEX_FILE"] = alternate.appendingPathComponent("index").path
        let provider = GitCLIRevisionProvider(environment: environment)
        let spec = try RevisionSpec(base: .commit("HEAD"), target: .index)
        let readable = try await GitCommandRunner(
            executableURL: provider.executableURL,
            environment: environment
        ).execute(["ls-files"], in: repository.url)
        try XCTSkipIf(readable.status != 0, "This git reads no shared index beside an alternate index")

        let comparison = try await provider.comparison(repositoryURL: repository.url, spec: spec)

        XCTAssertEqual(comparison.files.map(\.path), ["Value.swift"])
        XCTAssertEqual(
            try Self.newLines(comparison.files.first?.unifiedDiff, oldPath: "Value.swift", newPath: "Value.swift"),
            [DiffLineSpan(start: 13, count: 1)]
        )
    }

    /// The copy of a split index is flat, so it names no shared index; it is dated a second before the original,
    /// so git still compares the contents of the files it staged last; and it stays as it was taken: git, which
    /// would refresh a racily clean copy and split it again into a new shared index in the git directory, leaves it
    /// alone, so no shared index is written there.
    func testTheCopyOfASplitIndexIsFlatAndStaysAsTaken() async throws {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "core.splitIndex", "true"])
        try repository.git(["config", "splitIndex.sharedIndexExpire", "now"])
        try repository.write(Self.body, to: "Value.swift")
        try repository.write(Self.body, to: "Other.swift")
        try repository.commit("base")
        try repository.write(Self.body + "let staged = 1\n", to: "Value.swift")
        try repository.git(["add", "Value.swift"])
        let gitDirectory = repository.url.appendingPathComponent(".git", isDirectory: true)
        let shared = try Self.sharedIndexes(in: gitDirectory)
        XCTAssertEqual(shared.count, 1, "The index is split")
        let original = gitDirectory.appendingPathComponent("index")
        let originalDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: original.path)[.modificationDate] as? Date
        )
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil)

        let copy = try await GitIndexCopy.capture(runner: runner, topLevel: repository.url)
        defer { copy.remove() }

        var reading = runner
        reading.indexFile = copy.file
        let named = try await reading.string(
            ["-c", "core.splitIndex=true", "rev-parse", "--shared-index-path"],
            in: repository.url,
            context: "shared index"
        )
        XCTAssertTrue(named.hasSuffix("sharedindex.\(String(repeating: "0", count: 40))\n"), named)
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.file.path)
        let copyDate = try XCTUnwrap(attributes[.modificationDate] as? Date)
        XCTAssertEqual(copyDate.timeIntervalSince1970, originalDate.timeIntervalSince1970.rounded(.down) - 1)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.directory.path).sorted(), [
            "index", "index.lock"
        ])

        // Written again, the same text is a new file to git, which a diff of the working tree refreshes.
        try repository.write(Self.body, to: "Other.swift")
        let bytes = try Data(contentsOf: copy.file)
        let raw = try await reading.string(["diff", "--raw"], in: repository.url, context: "raw diff")
        XCTAssertEqual(raw, "")
        XCTAssertEqual(try Data(contentsOf: copy.file), bytes, "Git left the copy as it was")
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: copy.file.path)[.modificationDate] as? Date,
            copyDate
        )
        XCTAssertEqual(try Self.sharedIndexes(in: gitDirectory), shared)
        XCTAssertNoThrow(try repository.git(["status", "--porcelain"]))
    }
}
