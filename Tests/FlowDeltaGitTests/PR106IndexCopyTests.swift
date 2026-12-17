import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #106 for the copy of the index: the shared index of a split index is found by its
/// name, so no directory need be listed.
final class PR106IndexCopyTests: XCTestCase {
    /// Twelve lines that stay.
    private static let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()

    /// An index that `GIT_INDEX_FILE` names, split, with its shared index beside it rather than in the git
    /// directory, in a directory that can be searched but not listed. Git reads the shared index by its name there,
    /// but the copy linked each shared index it found by listing that directory, found none, and failed after its
    /// attempts. The shared index the original names is now linked by that name.
    func testAnAlternateSplitIndexInADirectoryThatCannotBeListedIsCopied() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write(Self.body, to: "Value.swift")
        try repository.commit("base")
        let manager = FileManager.default
        let alternate = manager.temporaryDirectory
            .appendingPathComponent("FlowDeltaGitTests-index-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: alternate, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alternate.path)
            try? FileManager.default.removeItem(at: alternate)
        }
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_INDEX_FILE"] = alternate.appendingPathComponent("index").path
        let provider = GitCLIRevisionProvider(environment: environment)
        let runner = GitCommandRunner(executableURL: provider.executableURL, environment: environment)
        _ = try await runner.run(["read-tree", "HEAD"], in: repository.url)
        try repository.write(Self.body + "let staged = 1\n", to: "Value.swift")
        _ = try await runner.run(["add", "Value.swift"], in: repository.url)
        _ = try await runner.run(["update-index", "--split-index"], in: repository.url)
        let gitDirectory = repository.url.appendingPathComponent(".git", isDirectory: true)
        let shared = try manager.contentsOfDirectory(atPath: gitDirectory.path).filter { $0.hasPrefix("sharedindex.") }
        XCTAssertEqual(shared.count, 1, "The index is split")
        for name in shared {
            try manager.moveItem(
                at: gitDirectory.appendingPathComponent(name),
                to: alternate.appendingPathComponent(name)
            )
        }
        try manager.setAttributes([.posixPermissions: 0o311], ofItemAtPath: alternate.path)
        try XCTSkipIf(
            (try? manager.contentsOfDirectory(atPath: alternate.path)) != nil,
            "This user lists any directory"
        )
        let staged = try await runner.execute(["diff", "--cached", "--name-only"], in: repository.url)
        try XCTSkipUnless(
            staged.status == 0 && staged.output == Data("Value.swift\n".utf8),
            "This git does not look for a shared index beside the index: \(staged.errorMessage)"
        )

        let comparison = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )

        XCTAssertEqual(comparison.files.map(\.path), ["Value.swift"])
        let file = try XCTUnwrap(comparison.files.first)
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        XCTAssertEqual(UnifiedFilePatch.hunks(in: patches, oldPath: file.path, newPath: file.path).map(\.newLines), [
            DiffLineSpan(start: 13, count: 1)
        ])
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alternate.path)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: alternate.path).sorted(), ["index"] + shared)
    }
}
