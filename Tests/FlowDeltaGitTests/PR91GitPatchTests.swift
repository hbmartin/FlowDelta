import FlowDeltaCore
import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #91, against patches the system git prints: a CJK file name, which git quotes with
/// octal escapes, reads as itself.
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
}
