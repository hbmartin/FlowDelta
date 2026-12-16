import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #95: a renamed file's diff names its paths to git, so the diff driver and binary
/// attributes of its paths apply and its change of mode is kept, and a Cargo manifest keeps the parts of a dotted key
/// apart, so a quoted key that holds a dot names one key, as Cargo reads it.
final class PR95FollowupTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// Lines that print each letter of `letters`, then twelve lines that stay, so that git finds the rename.
    private static func script(_ letters: String) -> String {
        letters.map { "print(\"\($0)\")\n" }.joined() + (1 ... 12).map { "print(\"keep \($0)\")\n" }.joined()
    }

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ diff: String?, oldPath: String, newPath: String) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(diff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: oldPath, newPath: newPath).map(\.newLines)
    }

    /// Whether the installed git lets a diff driver choose the diff algorithm, which git 2.40 added. FlowDelta
    /// supports git 2.30 and later, and an older git diffs every file with the default Myers algorithm.
    private static func diffDriversChooseTheAlgorithm(_ repository: TemporaryGitRepository) throws -> Bool {
        let words = try repository.git(["--version"]).split(separator: " ")
        let numbers = words.count > 2 ? words[2].split(separator: ".").prefix(2).compactMap { Int($0) } : []
        return numbers.count == 2 && (numbers[0], numbers[1]) >= (2, 40)
    }

    /// `diff.hist.algorithm` has git diff `*.py` files with the histogram algorithm, whose hunks here differ from
    /// those of the default Myers algorithm, and `*.rs` files are binary. A renamed file's diff names its paths to
    /// git, so both attributes apply as they do when the installed git diffs the two paths: between commits, from a
    /// commit to the index and to the working tree. From git 2.40, the script's new lines are then 1-2 and 5-8, as
    /// `--format ranges` lists them, and not Myers's 1-2, 4, 6 and 8.
    func testARenamedFileKeepsTheDiffAttributesOfItsPaths() async throws {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "diff.hist.algorithm", "histogram"])
        try repository.write("*.py diff=hist\n*.rs binary\n", to: ".gitattributes")
        try repository.write(Self.script("cddac"), to: "old.py")
        try repository.write("fn a() {}\nfn b() {}\nfn c() {}\nfn d() {}\n", to: "old.rs")
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.git(["mv", "old.py", "new.py"])
        try repository.git(["mv", "old.rs", "new.rs"])
        try repository.write(Self.script("aadadbad"), to: "new.py")
        try repository.write("fn a() {}\nfn b() {}\nfn c() {}\nfn e() {}\n", to: "new.rs")
        let histogram = [DiffLineSpan(start: 1, count: 2), DiffLineSpan(start: 5, count: 4)]
        let choosesTheAlgorithm = try Self.diffDriversChooseTheAlgorithm(repository)

        for (target, side) in [(RevisionEndpoint.workingTree, Command.Side.workingTree), (.index, .index)] + [
            (.commit("HEAD"), .commit("HEAD"))
        ] {
            if target == .index {
                try repository.git(["add", "-A"])
            } else if target == .commit("HEAD") {
                try repository.commit("target")
            }
            let paths = try repository.git(
                Command.arguments(base: .commit(base), target: side, path: "new.py", oldPath: "old.py")
            )
            let native = try Self.newLines(paths, oldPath: "old.py", newPath: "new.py")
            if choosesTheAlgorithm {
                XCTAssertEqual(native, histogram, "\(target): \(paths)")
            }
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: target)
            )
            let pairs = comparison.files.map { [$0.old?.path, $0.new?.path] }
            XCTAssertEqual(pairs, [["old.py", "new.py"], ["old.rs", "new.rs"]], "\(target)")
            let script = try XCTUnwrap(comparison.files.first)
            XCTAssertEqual(
                try Self.newLines(script.unifiedDiff, oldPath: "old.py", newPath: "new.py"),
                native,
                "\(target): \(script.unifiedDiff ?? "nil")"
            )
            let binary = try XCTUnwrap(comparison.files.last?.unifiedDiff)
            XCTAssertTrue(binary.contains("Binary files a/old.rs and b/new.rs differ\n"), "\(target): \(binary)")
            XCTAssertFalse(binary.contains("@@"), "\(target): \(binary)")
        }

        let myers = try repository.git(["diff", "-U0", "--diff-algorithm=myers", "\(base):old.py", "HEAD:new.py"])
        XCTAssertEqual(try Self.newLines(myers, oldPath: "old.py", newPath: "new.py"), [
            DiffLineSpan(start: 1, count: 2), DiffLineSpan(start: 4, count: 1),
            DiffLineSpan(start: 6, count: 1), DiffLineSpan(start: 8, count: 1)
        ])
    }

    /// A file renamed and made executable keeps the change of mode in its diff, between commits and from a commit to
    /// the index: as the only change when its bytes are the same, and before its hunk when they changed.
    func testARenamedFileKeepsItsModeChange() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("let a = 1\nlet b = 2\n", to: "Same.swift")
        try repository.write("let c = 1\nlet d = 2\nlet e = 3\n", to: "Edited.swift")
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.move("Same.swift", to: "SameMoved.swift")
        try repository.move("Edited.swift", to: "EditedMoved.swift")
        try repository.write("let c = 1\nlet d = 2\nlet e = 4\n", to: "EditedMoved.swift")
        for path in ["SameMoved.swift", "EditedMoved.swift"] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: repository.url.appendingPathComponent(path).path
            )
        }
        try repository.git(["add", "-A"])
        let modes = "old mode 100644\nnew mode 100755\n"

        for target in [RevisionEndpoint.index, .commit("HEAD")] {
            if target == .commit("HEAD") {
                try repository.commit("target")
            }
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: target)
            )
            let same = try XCTUnwrap(comparison.files.first { $0.path == "SameMoved.swift" }?.unifiedDiff)
            XCTAssertTrue(same.hasPrefix("diff --git a/Same.swift b/SameMoved.swift\n\(modes)"), "\(target): \(same)")
            XCTAssertFalse(same.contains("@@"), "\(target): \(same)")
            let edited = try XCTUnwrap(comparison.files.first { $0.path == "EditedMoved.swift" }?.unifiedDiff)
            XCTAssertTrue(
                edited.hasPrefix("diff --git a/Edited.swift b/EditedMoved.swift\n\(modes)similarity index "),
                "\(target): \(edited)"
            )
            XCTAssertEqual(
                try Self.newLines(edited, oldPath: "Edited.swift", newPath: "EditedMoved.swift"),
                [DiffLineSpan(start: 3, count: 1)],
                "\(target): \(edited)"
            )
        }
    }

    /// `"edition.workspace"` is one key that Cargo does not know, so `edition = "2018"` beside it keeps the package at
    /// 2018. A dotted key or a `[package.edition]` table still inherits the workspace's edition.
    func testAQuotedKeyHoldingADotIsOneKey() {
        for literal in ["\"edition.workspace\" = true", "'edition.workspace' = true"] {
            let manifest = RustCargoManifest("[package]\nname = \"pkg\"\nedition = \"2018\"\n\(literal)")
            XCTAssertFalse(manifest.inheritsEdition, literal)
            XCTAssertEqual(manifest.edition, 2018, literal)
        }
        for inherited in [
            "[package]\nname = \"member\"\nedition.workspace = true",
            "[package]\nname = \"member\"\n[package.edition]\nworkspace = true",
            "package.name = \"member\"\npackage.edition.workspace = true"
        ] {
            var manifest = RustCargoManifest(inherited)
            XCTAssertTrue(manifest.inheritsEdition, inherited)
            manifest.inheritedEdition = 2018
            XCTAssertEqual(manifest.edition, 2018, inherited)
        }
    }
}
