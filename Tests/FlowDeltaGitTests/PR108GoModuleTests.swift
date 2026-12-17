import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #108 for the Go modules of files named outside ASCII: each file finds the `go.mod` of
/// its own directory's spelling, byte for byte.
final class PR108GoModuleTests: XCTestCase {
    /// `café`, its accent precomposed.
    private static let precomposed = "caf\u{E9}"
    /// `café`, its accent a combining mark after the `e`.
    private static let decomposed = "cafe\u{301}"

    /// The file of `comparison` at `path`, byte for byte.
    private static func file(_ path: String, in comparison: RevisionComparison) throws -> FileComparison {
        try XCTUnwrap(comparison.files.first { $0.path.utf8.elementsEqual(path.utf8) }, "\(Array(path.utf8))")
    }

    /// The comparison of a commit of `files` with one of the same files in which each Go file also declares `B()`.
    private static func comparison(
        of files: [(path: String, text: String)],
        in repository: TemporaryGitRepository? = nil,
        executableURL: URL? = nil
    ) async throws -> RevisionComparison {
        let repository = try repository ?? TemporaryGitRepository()
        let base = try repository.commitTree(files)
        let target = try repository.commitTree(files.map { file in
            (file.path, file.path.hasSuffix(".go") ? file.text + "\nfunc B() {}\n" : file.text)
        })
        return try await GitCLIRevisionProvider(executableURL: executableURL, environment: nil).comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )
    }

    /// Each spelling of `café` held its own `go.mod`, declaring `example.com/one` and `example.com/two`, and its own
    /// `a.go`. The directories, the manifests and the files were looked up by Swift strings, which take the two
    /// spellings for one, so both files had the module of whichever was read first. Each now has its own.
    func testEachSpellingOfADirectoryHasTheModuleOfItsOwnManifest() async throws {
        let comparison = try await Self.comparison(of: [
            (Self.precomposed + "/go.mod", "module example.com/one\n\ngo 1.22\n"),
            (Self.precomposed + "/a.go", "package one\n\nfunc A() {}\n"),
            (Self.decomposed + "/go.mod", "module example.com/two\n\ngo 1.22\n"),
            (Self.decomposed + "/a.go", "package two\n\nfunc A() {}\n")
        ])

        for (directory, module) in [(Self.precomposed, "example.com/one"), (Self.decomposed, "example.com/two")] {
            let file = try Self.file(directory + "/a.go", in: comparison)
            XCTAssertEqual(file.old?.goPackageImportPath, module, "\(Array(directory.utf8))")
            XCTAssertEqual(file.new?.goPackageImportPath, module, "\(Array(directory.utf8))")
        }
    }
}
