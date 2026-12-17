import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #108 for unified diffs: a file named outside ASCII is diffed by a glob pathspec made of
/// ASCII, rather than with the whole comparison, and the whole comparison's diff, when a file still needs it, counts
/// against the limit on diffs running at once and is read as it arrives.
final class PR108DiffTests: XCTestCase {
    /// Ten lines, and the same with the fifth edited.
    private static let lines = (1 ... 10).map { "let value\($0) = \($0)\n" }
    private static let body = lines.joined()
    private static let edited = lines.enumerated().map { $0.offset == 4 ? "let value5 = 50\n" : $0.element }.joined()

    /// The file of `comparison` at `path`, byte for byte.
    private static func file(_ path: String, in comparison: RevisionComparison) throws -> FileComparison {
        try XCTUnwrap(comparison.files.first { $0.path.utf8.elementsEqual(path.utf8) }, "\(Array(path.utf8))")
    }

    /// The target lines of each hunk of a file's diff.
    private static func newLines(_ file: FileComparison) throws -> [DiffLineSpan] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: file.old?.path ?? file.path, newPath: file.path)
            .map(\.newLines)
    }

    /// A git that runs `/usr/bin/git` and notes the arguments of each of its runs, a line apiece, in `log`.
    private static func git(noting log: URL, in repository: TemporaryGitRepository) throws -> URL {
        try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        exec /usr/bin/git "$@"
        """)
    }

    /// The unified diffs `log` noted, each as its arguments.
    private static func unifiedDiffs(in log: URL) throws -> [String] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
            .filter { $0.contains(" -U0 ") }
    }

    /// Ten files named in ASCII and two named outside ASCII whose glob pathspecs, `caf??.swift`, select each other,
    /// so that they take their patches from the whole comparison's diff, had their fifth lines edited. That diff ran
    /// beside eight others, so nine unified diffs ran at once. It now counts against the limit of eight.
    func testTheWholeComparisonsDiffCountsAgainstTheLimitOnDiffsRunningAtOnce() async throws {
        let repository = try TemporaryGitRepository()
        let names = (1 ... 10).map { "File\($0).swift" } + ["caf\u{E9}.swift", "caf\u{E8}.swift"]
        let base = try repository.commitTree(names.map { ($0, Self.body) })
        let target = try repository.commitTree(names.map { ($0, Self.edited) })
        let running = repository.url.appendingPathComponent(".git/flowdelta-running", isDirectory: true)
        try FileManager.default.createDirectory(at: running, withIntermediateDirectories: true)
        let counts = repository.url.appendingPathComponent(".git/flowdelta-counts")
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        // Each unified diff notes how many are running as it starts, and stays running long enough for the others
        // to start beside it.
        let executable = try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case " $* " in
        *" -U0 "*)
            marker='\(running.path)/'$$
            : > "$marker"
            ls '\(running.path)' | wc -l >> '\(counts.path)'
            sleep 0.4
            /usr/bin/git "$@"
            status=$?
            rm -f "$marker"
            exit $status
            ;;
        *) exec /usr/bin/git "$@" ;;
        esac
        """)

        let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil).comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        XCTAssertEqual(comparison.files.count, names.count)
        for name in names {
            let file = try Self.file(name, in: comparison)
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 5, count: 1)], file.unifiedDiff ?? "nil")
            XCTAssertEqual(file.unifiedDiff?.components(separatedBy: "diff --git ").count, 2)
        }
        let diffs = try Self.unifiedDiffs(in: log)
        XCTAssertEqual(diffs.filter { $0.hasSuffix(" --") }.count, 1, diffs.joined(separator: "\n"))
        let peak = try String(contentsOf: counts, encoding: .utf8).split(separator: "\n")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.max()
        XCTAssertEqual(peak, GitComparisonPlan.maximumConcurrentDiffs)
    }
}
