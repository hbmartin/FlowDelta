import FlowDeltaCore
import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #91, against patches the system git prints: a CJK file name, which git quotes with
/// octal escapes, reads as itself, a hunk heading holding a form feed keeps its hunk, a file name that starts with
/// a combining mark loses its side prefix, and a renamed file's diff pairs its paths as the whole comparison does.
final class PR91GitPatchTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// With `core.quotePath` at its default, git writes `界.swift` as `"a/\347\225\214.swift"`, and the provider and
    /// a host reading the command's output both find the file's patch and its hunk.
    func testAFileWithACJKNameKeepsItsPatch() async throws {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "core.quotePath", "true"])
        let path = "\u{754C}.swift"
        try repository.write("let a = 1\nlet b = 2\n", to: path)
        try repository.commit("base")
        try repository.write("let a = 1\nlet b = 3\n", to: path)
        try repository.commit("target")
        let (base, target) = try (repository.objectID("HEAD^"), repository.objectID("HEAD"))

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            base: base,
            target: target
        )

        XCTAssertEqual(comparison.files.map(\.path), [path])
        let diff = try XCTUnwrap(comparison.files.first?.unifiedDiff)
        XCTAssertTrue(diff.contains(#"+++ "b/\347\225\214.swift""#), diff)
        let patches = try UnifiedDiffParser().parse(diff)
        XCTAssertEqual(patches.map(\.newPath), [path])
        XCTAssertEqual(patches.flatMap(\.hunks).map(\.newLines), [DiffLineSpan(start: 2, count: 1)])
        let output = try repository.git(Command.arguments(base: .commit(base), target: .commit(target), path: path))
        XCTAssertEqual(Command.patch(in: output, path: path), diff)
    }

    /// Git heads a hunk with the line before it that starts with a letter, here a statement whose comment holds a
    /// form feed. The heading is the hunk's context, and the hunk still reads.
    func testAHeadingHoldingAFormFeedKeepsTheHunk() async throws {
        let repository = try TemporaryGitRepository()
        let heading = "value = 1  # note\u{0C}more"
        try repository.write("\(heading)\nx = 1\n", to: "a.py")
        try repository.commit("base")
        try repository.write("\(heading)\nx = 2\n", to: "a.py")
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            base: "HEAD^",
            target: "HEAD"
        )

        let diff = try XCTUnwrap(comparison.files.first?.unifiedDiff)
        XCTAssertTrue(diff.contains("\n@@ -2 +2 @@ \(heading)\n"), diff)
        let hunks = try UnifiedDiffParser().parse(diff).flatMap(\.hunks)
        XCTAssertEqual(hunks.map(\.context), [heading])
        XCTAssertEqual(hunks.map(\.newLines), [DiffLineSpan(start: 2, count: 1)])
        XCTAssertEqual(hunks.first?.lines.filter { !$0.isEmpty }, ["-x = 1", "+x = 2"])
    }

    /// A file name that starts with U+0301 joins the mark to the `/` of its `a/` or `b/` prefix as one `Character`.
    /// When such a file becomes a directory of the same name, each path still keeps only its own patch, with git
    /// quoting the name or not.
    func testAFileNameStartingWithACombiningMarkKeepsOnlyItsOwnPatch() async throws {
        let path = "\u{301}Value.swift"
        let child = "\u{301}Value.swift/Child.swift"
        for quotePath in ["true", "false"] {
            let repository = try TemporaryGitRepository()
            try repository.git(["config", "core.quotePath", quotePath])
            try repository.write("let a = 1\nlet b = 2\n", to: path)
            try repository.commit("file")
            try repository.remove(path)
            try repository.write("struct Child {}\n", to: child)
            try repository.commit("directory")
            let (base, target) = try (repository.objectID("HEAD^"), repository.objectID("HEAD"))

            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                base: base,
                target: target
            )

            XCTAssertEqual(comparison.files.map(\.path), [path, child], quotePath)
            for file in comparison.files {
                let diff = try XCTUnwrap(file.unifiedDiff)
                XCTAssertEqual(diff.components(separatedBy: "diff --git ").count, 2, "\(quotePath): \(diff)")
                let output = try repository.git(
                    Command.arguments(base: .commit(base), target: .commit(target), path: file.path)
                )
                XCTAssertEqual(Command.patch(in: output, path: file.path), diff, quotePath)
            }
            let value = try XCTUnwrap(comparison.files.first?.unifiedDiff)
            XCTAssertFalse(value.contains("Child"), "\(quotePath): \(value)")
            let output = try repository.git(Command.arguments(base: .commit(base), target: .commit(target), path: path))
            let patches = try UnifiedDiffParser().parse(output)
            XCTAssertEqual(patches.map(\.oldPath), [path, nil], quotePath)
            XCTAssertEqual(patches.map(\.newPath), [nil, child], quotePath)
            XCTAssertEqual(UnifiedFilePatch.hunks(in: patches, oldPath: path, newPath: nil).count, 1, quotePath)
        }
    }

    /// `foo.swift` became `bar.swift`, and a directory `foo.swift` took its place, whose `Child.swift` is the old
    /// `baz.swift`. The whole comparison pairs `foo.swift` with `bar.swift`, but a diff of only their paths also
    /// sees `foo.swift/Child.swift`, closer to the old file, and pairs it instead, which would make `bar.swift` a
    /// new file. The renamed file's diff leaves out the directories of its names, so it keeps the comparison's
    /// pairing.
    func testARenamedFileKeepsTheComparisonsPairingWhenADirectoryTakesItsOldPath() async throws {
        let repository = try TemporaryGitRepository()
        let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()
        try repository.write(body, to: "foo.swift")
        try repository.write(body + "let other = 1\n", to: "baz.swift")
        try repository.commit("base")
        try repository.remove("foo.swift")
        try repository.remove("baz.swift")
        try repository.write(body + "let extra1 = 0\nlet extra2 = 0\nlet extra3 = 0\n", to: "bar.swift")
        try repository.write(body + "let other = 1\n", to: "foo.swift/Child.swift")
        try repository.commit("target")
        let (base, target) = try (repository.objectID("HEAD^"), repository.objectID("HEAD"))
        let pathspec = try repository.git(
            Command.arguments(base: .commit(base), target: .commit(target), path: "bar.swift", oldPath: "foo.swift")
        )
        XCTAssertTrue(
            pathspec.contains("rename to foo.swift/Child.swift"),
            "Git pairs the paths otherwise: \(pathspec)"
        )

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            base: base,
            target: target
        )

        let renamed = try XCTUnwrap(comparison.files.first { $0.new?.path == "bar.swift" })
        XCTAssertEqual(renamed.old?.path, "foo.swift")
        let diff = try XCTUnwrap(renamed.unifiedDiff)
        let patches = try UnifiedDiffParser().parse(diff)
        XCTAssertEqual(patches.map(\.oldPath), ["foo.swift"], diff)
        XCTAssertEqual(patches.map(\.newPath), ["bar.swift"], diff)
        let hunks = UnifiedFilePatch.hunks(in: patches, oldPath: "foo.swift", newPath: "bar.swift")
        XCTAssertEqual(hunks.map(\.oldLines), [DiffLineSpan(start: 12, count: 0)], diff)
        XCTAssertEqual(hunks.map(\.newLines), [DiffLineSpan(start: 13, count: 3)], diff)

        let child = try XCTUnwrap(comparison.files.first { $0.new?.path == "foo.swift/Child.swift" })
        XCTAssertEqual(child.old?.path, "baz.swift")
        XCTAssertEqual(try UnifiedDiffParser().parse(XCTUnwrap(child.unifiedDiff)).flatMap(\.hunks), [])

        // A file renamed in the working tree is diffed the same way.
        try repository.git(["mv", "bar.swift", "qux.swift"])
        try repository.write(body + "let extra1 = 0\nlet extra2 = 0\nlet extra3 = 1\n", to: "qux.swift")
        let working = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(target), target: .workingTree)
        )
        let moved = try XCTUnwrap(working.files.first)
        XCTAssertEqual([moved.old?.path, moved.new?.path], ["bar.swift", "qux.swift"])
        let movedHunks = try UnifiedDiffParser().parse(XCTUnwrap(moved.unifiedDiff)).flatMap(\.hunks)
        XCTAssertEqual(movedHunks.map(\.newLines), [DiffLineSpan(start: 15, count: 1)])
    }

    /// A renamed file's diff is git's diff of its two paths, so its headers name the paths as git writes them: quoted
    /// when a path holds a double quote, a tab or a byte outside ASCII, with a tab after a `---` or `+++` path that
    /// holds a space, and in a binary file's `Binary files` line too. Its arguments name the paths as literal
    /// pathspecs and leave out the directories of their names, on any pair of sides. Where a path is outside ASCII,
    /// they diff the whole comparison instead, and `patch(in:path:oldPath:)` keeps the file's patch.
    func testARenamedFilesDiffNamesThePathsAsGitDoes() throws {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "core.quotePath", "true"])
        let body = (1 ... 6).map { "let value\($0) = \($0)\n" }.joined()
        let renames = [
            ("Old.swift", "New.swift"),
            ("Old Name.swift", "New \"Name\" \u{754C}.swift"),
            ("t\tab.swift", "\u{301}x.swift")
        ]
        for (old, _) in renames {
            try repository.write(body + "let a = 1\n", to: old)
        }
        let bytes = Data(repeating: 0x61, count: 64) + [0x00]
        try repository.write(bytes + [0x62, 0x0A], to: "Old.bin")
        try repository.commit("base")
        for (old, new) in renames {
            try repository.remove(old)
            try repository.write(body + "let a = 2\n", to: new)
        }
        try repository.remove("Old.bin")
        try repository.write(bytes + [0x63, 0x0A], to: "New.bin")
        try repository.commit("target")
        let (base, target) = try (repository.objectID("HEAD^"), repository.objectID("HEAD"))

        for (old, new) in renames + [("Old.bin", "New.bin")] {
            let named = try Command.patch(
                in: repository.git(
                    Command.renameArguments(base: .commit(base), target: .commit(target), oldPath: old, newPath: new)
                ),
                path: new,
                oldPath: old
            )
            let paths = try Command.patch(
                in: repository.git(
                    Command.arguments(base: .commit(base), target: .commit(target), path: new, oldPath: old)
                ),
                path: new,
                oldPath: old
            )
            XCTAssertTrue(paths.contains("\nrename to "), paths)
            XCTAssertEqual(named, paths, "\(old) -> \(new)")
            if new.hasSuffix(".bin") {
                XCTAssertTrue(named.contains("\nBinary files "), named)
            } else {
                let patches = try UnifiedDiffParser().parse(named)
                XCTAssertEqual(patches.map(\.oldPath), [old], named)
                XCTAssertEqual(patches.map(\.newPath), [new], named)
            }
        }
        let pathspecs = ["--", ":(literal)Old.swift", ":(literal)1:N.swift"]
            + [":(exclude,literal)Old.swift/", ":(exclude,literal)1:N.swift/"]
        for (base, target, revisions) in [
            (Command.Side.commit("1111"), Command.Side.commit("2222"), ["1111", "2222"]),
            (.commit("1111"), .index, ["--cached", "1111"]),
            (.commit("1111"), .workingTree, ["1111"]),
            (.index, .workingTree, [])
        ] {
            XCTAssertEqual(
                try Command.renameArguments(base: base, target: target, oldPath: "Old.swift", newPath: "1:N.swift"),
                ["--no-literal-pathspecs", "diff"] + Command.options + ["--find-renames"] + revisions + pathspecs,
                "\(base) -> \(target)"
            )
        }
        XCTAssertThrowsError(try Command.renameArguments(base: .index, target: .index, oldPath: "a", newPath: "b"))
    }
}
