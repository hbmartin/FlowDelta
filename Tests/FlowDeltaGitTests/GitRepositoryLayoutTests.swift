import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

final class GitRepositoryLayoutTests: XCTestCase {
    func testRepositorySubdirectoryDiffsFromTheTopLevel() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// base\n", to: "Sources/Value.swift")
        try repository.write("// top\n", to: "Top.swift")
        try repository.commit("base")
        try repository.write("// target\n", to: "Sources/Value.swift")
        try repository.write("// top target\n", to: "Top.swift")
        try repository.commit("target")
        try repository.write("// untracked\n", to: "Untracked.swift")
        let provider = GitCLIRevisionProvider()
        let expected = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")

        XCTAssertEqual(expected.files.map(\.path), ["Sources/Value.swift", "Top.swift"])
        XCTAssertEqual(
            expected.files[0].unifiedDiff,
            try repository.git(["diff", "-U0", "--no-color", "HEAD^", "HEAD", "--", "Sources/Value.swift"])
        )
        for directory in ["Sources", ".git"] {
            let comparison = try await provider.comparison(
                repositoryURL: repository.url.appendingPathComponent(directory, isDirectory: true),
                base: "HEAD^",
                target: "HEAD"
            )
            XCTAssertEqual(comparison, expected, directory)
        }
        let worktree = try await provider.comparison(
            repositoryURL: repository.url.appendingPathComponent("Sources", isDirectory: true),
            spec: RevisionSpec(base: .commit("HEAD^"), target: .workingTree)
        )
        XCTAssertEqual(worktree.files.map(\.path), ["Sources/Value.swift", "Top.swift", "Untracked.swift"])
        XCTAssertEqual(worktree.files.map { $0.new?.text }, ["// target\n", "// top target\n", "// untracked\n"])
        XCTAssertTrue(worktree.files.allSatisfy { $0.unifiedDiff?.contains("\n@@ ") == true }, "\(worktree.files)")
    }

    func testBareRepositoryComparesCommits() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// base\n", to: "Value.swift")
        try repository.commit("base")
        try repository.write("// target\n", to: "Value.swift")
        try repository.commit("target")
        let bare = repository.url.appendingPathComponent("bare.git", isDirectory: true)
        try repository.git(["clone", "-q", "--bare", repository.url.path, bare.path])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: bare,
            base: "HEAD^",
            target: "HEAD"
        )
        let expected = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            base: "HEAD^",
            target: "HEAD"
        )

        XCTAssertEqual(comparison, expected)
    }

    func testGitDirectoryOutsideItsWorkTreeComparesTheWorkTree() async throws {
        let repository = try TemporaryGitRepository()
        let store = repository.url.appendingPathComponent("store.git", isDirectory: true)
        let work = repository.url.appendingPathComponent("work", isDirectory: true)
        try repository.git(["init", "-q", "--separate-git-dir", store.path, "work"])
        let identity = ["-c", "user.name=FlowDelta Tests", "-c", "user.email=flowdelta@example.invalid"]
        try repository.git(["-C", "work", "config", "core.worktree", work.path])
        try repository.write("// base\n", to: "work/Value.swift")
        try repository.git(["-C", "work", "add", "-A"])
        try repository.git(identity + ["-C", "work", "commit", "-q", "--no-gpg-sign", "-m", "base"])
        try repository.write("// changed\n", to: "work/Value.swift")
        try repository.write("// new\n", to: "work/New.swift")
        let spec = try RevisionSpec(base: .commit("HEAD"), target: .workingTree)

        let comparison = try await GitCLIRevisionProvider().comparison(repositoryURL: store, spec: spec)
        let expected = try await GitCLIRevisionProvider().comparison(repositoryURL: work, spec: spec)

        XCTAssertEqual(comparison, expected)
        XCTAssertEqual(comparison.files.map(\.path), ["New.swift", "Value.swift"])
        XCTAssertEqual(comparison.files.map { $0.new?.text }, ["// new\n", "// changed\n"])
    }

    func testPathspecsAreLiteral() async throws {
        let repository = try TemporaryGitRepository()
        let paths = ["*.swift", "[id].swift", "d.swift", "i.swift"]
        for path in paths {
            try repository.write("// base \(path)\n", to: path)
        }
        try repository.commit("base")
        for path in paths {
            try repository.write("// target \(path)\n", to: path)
        }
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            base: "HEAD^",
            target: "HEAD"
        )

        XCTAssertEqual(comparison.files.map(\.path), paths)
        for file in comparison.files {
            let diff = try XCTUnwrap(file.unifiedDiff)
            XCTAssertEqual(diff.components(separatedBy: "diff --git ").count, 2, diff)
            XCTAssertEqual(
                diff,
                try repository.git([
                    "--literal-pathspecs",
                    "diff",
                    "-U0",
                    "--no-color",
                    "HEAD^",
                    "HEAD",
                    "--",
                    file.path
                ])
            )
        }
    }

    func testFileRemovedFromTheIndexButStillOnDiskIsOneModification() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// v1\n", to: "Value.swift")
        try repository.write("// same\n", to: "Same.swift")
        try repository.write("// other\n", to: "Other.swift")
        try repository.commit("base")
        let head = try repository.objectID("HEAD")
        try repository.git(["rm", "-q", "--cached", "Value.swift", "Same.swift"])
        try repository.write("// v2\n", to: "Value.swift")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        )

        assertPathsAreUnique(comparison)
        XCTAssertEqual(comparison.files.map(\.path), ["Same.swift", "Value.swift"])
        let value = comparison.files[1]
        XCTAssertEqual(
            value.old,
            SourceSnapshot(path: "Value.swift", revision: RevisionIdentity(head), language: .swift, text: "// v1\n")
        )
        XCTAssertEqual(
            value.new,
            SourceSnapshot(path: "Value.swift", revision: .workingTree, language: .swift, text: "// v2\n")
        )
        let diff = try XCTUnwrap(value.unifiedDiff)
        XCTAssertTrue(diff.hasPrefix("diff --git a/Value.swift b/Value.swift\n"), diff)
        XCTAssertTrue(diff.hasSuffix("--- a/Value.swift\n+++ b/Value.swift\n@@ -1 +1 @@\n-// v1\n+// v2\n"), diff)
        XCTAssertEqual(comparison.files[0].old?.text, comparison.files[0].new?.text)
        XCTAssertEqual(comparison.files[0].unifiedDiff, "")
    }

    func testDiffsIgnoreExternalDiffAndTextconv() async throws {
        let repository = try TemporaryGitRepository()
        let external = try repository.executable(named: "external-diff", script: "#!/bin/sh\necho EXTERNAL\n")
        try repository.git(["config", "diff.external", external.path])
        try repository.git(["config", "diff.upper.textconv", "tr a-z A-Z <"])
        try repository.write("*.swift diff=upper\n", to: ".gitattributes")
        try repository.write("// base\n", to: "Value.swift")
        try repository.commit("base")
        try repository.write("// target\n", to: "Value.swift")
        try repository.commit("target")
        try repository.write("// new\n", to: "New.swift")
        let provider = GitCLIRevisionProvider()

        let commits = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let worktree = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD^"), target: .workingTree)
        )

        XCTAssertEqual(
            commits.files.first?.unifiedDiff,
            try repository.git(
                ["diff", "-U0", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD^", "HEAD", "--", "Value.swift"]
            )
        )
        XCTAssertEqual(worktree.files.map(\.path), ["New.swift", "Value.swift"])
        for file in commits.files + worktree.files {
            let diff = try XCTUnwrap(file.unifiedDiff)
            XCTAssertTrue(diff.contains("\n@@ "), diff)
            XCTAssertFalse(diff.contains("EXTERNAL"), diff)
            XCTAssertFalse(diff.contains("TARGET") || diff.contains("NEW"), diff)
        }
    }

    func testUnreadableWorkingTreeFileIsReportedByPath() throws {
        let repository = try TemporaryGitRepository()
        try FileManager.default.createDirectory(
            at: repository.url.appendingPathComponent("Folder.swift", isDirectory: true),
            withIntermediateDirectories: true
        )
        let reader = WorkingTreeReader(rootURL: repository.url)

        for path in ["Missing.swift", "Folder.swift"] {
            XCTAssertThrowsError(try reader.snapshot(path: path, language: .swift, limit: 1024)) { error in
                guard case let .workingTreeFileUnreadable(failedPath, reason)? = error as? GitRevisionProviderError
                else { return XCTFail("Unexpected error: \(error)") }
                XCTAssertEqual(failedPath, path)
                XCTAssertFalse(reason.isEmpty)
                XCTAssertTrue((error as? GitRevisionProviderError)?.description.contains(path) == true)
            }
        }
    }
}
