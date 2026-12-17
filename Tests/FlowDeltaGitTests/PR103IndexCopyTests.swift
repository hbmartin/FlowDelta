import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #103 for the copy of the index: an index whose name holds a newline is the one
/// copied.
final class PR103IndexCopyTests: XCTestCase {
    /// Twelve lines that stay.
    private static let body = (1 ... 12).map { "let value\($0) = \($0)\n" }.joined()

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ file: FileComparison?) throws -> [DiffLineSpan] {
        let file = try XCTUnwrap(file)
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: file.old?.path ?? file.path, newPath: file.path)
            .map(\.newLines)
    }

    /// An index that `GIT_INDEX_FILE` names `odd\nindex`, with a newline in its name, is the one git reads. The
    /// paths `rev-parse` printed for the index and its shared index were split at each newline, so the copy came
    /// from `odd`, which did not exist, git read an empty index in its place, and the staged file read as removed.
    /// The index's path is now asked for alone, and only the newline git ends it with is removed.
    func testAnIndexWhoseNameHoldsANewlineIsCopied() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write(Self.body, to: "Value.swift")
        try repository.commit("base")
        let alternate = repository.url.appendingPathComponent(".git/odd\nindex")
        try FileManager.default.copyItem(at: repository.url.appendingPathComponent(".git/index"), to: alternate)
        try repository.write(Self.body + "let staged = 1\n", to: "Value.swift")
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_INDEX_FILE"] = alternate.path
        let provider = GitCLIRevisionProvider(environment: environment)
        _ = try await GitCommandRunner(executableURL: provider.executableURL, environment: environment)
            .run(["add", "Value.swift"], in: repository.url)

        let comparison = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )

        XCTAssertEqual(comparison.files.map(\.path), ["Value.swift"])
        XCTAssertNotNil(comparison.files.first?.new)
        XCTAssertEqual(try Self.newLines(comparison.files.first), [DiffLineSpan(start: 13, count: 1)])
    }
}
