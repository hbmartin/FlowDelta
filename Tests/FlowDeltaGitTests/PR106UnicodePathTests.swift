import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #106 for paths outside ASCII: Foundation on macOS passes every argument with its
/// accents decomposed, so no such path reaches git as an argument, and each file named by one takes its patch from a
/// diff that names it by a glob in ASCII, or from the whole comparison's diff, the same on every platform, for either
/// normalization and either setting of `core.precomposeUnicode`.
final class PR106UnicodePathTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// `é.swift`, its accent precomposed.
    private static let precomposed = "\u{E9}.swift"
    /// `é.swift`, its accent a combining mark after the `e`.
    private static let decomposed = "e\u{301}.swift"
    /// Ten lines, and the same with the fifth edited.
    private static let lines = (1 ... 10).map { "let value\($0) = \($0)\n" }
    private static let body = lines.joined()
    private static let edited = lines.enumerated().map { $0.offset == 4 ? "let value5 = 50\n" : $0.element }.joined()

    /// A git that runs `/usr/bin/git` and notes the arguments of each of its runs, a line apiece, in `log`.
    private static func git(noting log: URL, in repository: TemporaryGitRepository) throws -> URL {
        try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exec /usr/bin/git "$@"
        """)
    }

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

    /// `é.swift`, committed with its accent decomposed in a repository whose `core.precomposeUnicode` is off, had its
    /// fifth line edited. Every diff that named paths turned the setting on, git composed the path Foundation passed
    /// it, matched no file, and the edit was lost. No path outside ASCII now reaches git as an argument: the file
    /// takes its patch from a diff by its glob pathspec in ASCII, as `GitPath.globPathspec(_:)` makes it, whose
    /// headers spell its path as it was committed. The same holds for either name, either setting, and a commit or the
    /// index as the target.
    func testAFileNamedOutsideASCIIKeepsItsEditedLineWhateverItsNormalizationAndTheSetting() async throws {
        for (name, setting) in [
            (Self.decomposed, "false"), (Self.decomposed, "true"), (Self.precomposed, "false"),
            (Self.precomposed, "true")
        ] {
            let repository = try TemporaryGitRepository()
            try repository.git(["config", "core.precomposeUnicode", setting])
            let nested = "Nest/" + name
            let base = try repository.commitTree([(name, Self.body), (nested, Self.body), ("Plain.swift", Self.body)])
            let target = try repository.commitTree([
                (name, Self.edited), (nested, Self.edited), ("Plain.swift", Self.edited)
            ])
            let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
            let executable = try Self.git(noting: log, in: repository)

            for endpoint in [RevisionEndpoint.commit(target), .index] {
                let context = "\(Array(name.utf8)) with core.precomposeUnicode=\(setting) to \(endpoint)"
                try? FileManager.default.removeItem(at: log)
                let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil)
                    .comparison(
                        repositoryURL: repository.url,
                        spec: RevisionSpec(base: .commit(base), target: endpoint)
                    )

                XCTAssertEqual(comparison.files.count, 3, context)
                for path in [name, nested, "Plain.swift"] {
                    let file = try Self.file(path, in: comparison)
                    XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 5, count: 1)], context)
                    XCTAssertEqual(file.unifiedDiff?.components(separatedBy: "diff --git ").count, 2, context)
                }
                let runs = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
                XCTAssertEqual(runs.filter { $0.contains(" -U0 ") && $0.hasSuffix(" --") }.count, 0, context)
                for path in [name, nested] {
                    let pathspec = " -- \(GitPath.globPathspec(path)) \(GitPath.globDirectoryExclusion(path))"
                    XCTAssertEqual(runs.filter { $0.contains(" -U0 ") && $0.hasSuffix(pathspec) }.count, 1, context)
                }
                XCTAssertEqual(runs.filter { $0.hasSuffix(" -- Plain.swift") }.count, 1, context)
                XCTAssertEqual(runs.filter { !$0.utf8.allSatisfy { $0 < 0x80 } }, [], context)
            }
        }
    }

    /// A file's arguments name its paths only when they are ASCII, and otherwise diff the whole comparison, whose
    /// output `patch(in:path:oldPath:)` keeps the file's patch of, as a renamed file's do. No list turns on
    /// `core.precomposeUnicode`.
    func testArgumentsNameOnlyPathsInASCII() throws {
        let whole = ["--literal-pathspecs", "diff"] + Command.options + ["--find-renames", "1111", "2222", "--"]
        let arguments = { (path: String, oldPath: String?) in
            try Command.arguments(base: .commit("1111"), target: .commit("2222"), path: path, oldPath: oldPath)
        }
        XCTAssertEqual(try arguments("B.swift", "A.swift"), whole + ["A.swift", "B.swift"])
        for (path, oldPath) in [
            (Self.precomposed, nil), (Self.decomposed, nil), ("A.swift", Self.precomposed), ("\u{2028}.swift", nil)
        ] {
            XCTAssertEqual(try arguments(path, oldPath), whole, "\(Array(path.utf8))")
        }
    }

    /// A Go package in `café`, whose `go.mod` there declares its module, was read with `cat-file <rev>:café/go.mod`,
    /// whose path git on macOS read decomposed unless the repository precomposes arguments, so the manifest of a
    /// directory committed precomposed there, or decomposed elsewhere, was not found, and the package had no import
    /// path. A manifest whose path is not ASCII is now asked for on git's standard input, byte for byte.
    func testAGoModuleInADirectoryNamedOutsideASCIIIsFound() async throws {
        for (directory, setting) in [("caf\u{E9}", "false"), ("cafe\u{301}", "true")] {
            let repository = try TemporaryGitRepository()
            try repository.git(["config", "core.precomposeUnicode", setting])
            let manifest = (directory + "/go.mod", "module example.com/caf\n\ngo 1.22\n")
            let source = directory + "/sub/value.go"
            let base = try repository.commitTree([manifest, (source, "package sub\n\nfunc A() {}\n")])
            let target = try repository.commitTree([manifest, (source, "package sub\n\nfunc A() { B() }\n")])

            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: .commit(target))
            )

            let file = try Self.file(source, in: comparison)
            let context = "\(Array(directory.utf8)) with core.precomposeUnicode=\(setting)"
            XCTAssertEqual(file.old?.goPackageImportPath, "example.com/caf/sub", context)
            XCTAssertEqual(file.new?.goPackageImportPath, "example.com/caf/sub", context)
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 3, count: 1)], context)
        }
    }
}
