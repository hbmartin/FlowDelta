import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #108 for unified diffs: a file named outside ASCII is diffed by a glob pathspec made of
/// ASCII, rather than with the whole comparison, and the whole comparison's diff, when a file still needs it, counts
/// against the limit on diffs running at once and is read as it arrives.
final class PR108DiffTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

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
            sleep 0.5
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
        // Some diffs ran at once, and no more than the limit.
        XCTAssertGreaterThan(peak ?? 0, 1)
        XCTAssertLessThanOrEqual(peak ?? 0, GitComparisonPlan.maximumConcurrentDiffs)
    }

    /// `Café.swift`, with either spelling of its accent, had one line edited beside a new text file of several
    /// megabytes. The file's diff was the whole comparison's, which held the large file's patch, all of it read
    /// into memory before the file's own was kept. It is now diffed by a glob pathspec in ASCII, `Caf??.swift` or
    /// `Cafe??.swift`, which selects it alone, and no diff holds the large file.
    func testAFileNamedOutsideASCIIIsDiffedByAGlobPathspecThatLeavesOutALargeUnrelatedFile() async throws {
        let large = Data((0 ..< 120_000).map { "line \($0) of a large text file that no diff of Café needs\n" }
            .joined().utf8)
        for (name, pattern) in [
            ("Caf\u{E9}.swift", ":(glob)Caf??.swift :(exclude,literal)Caf??.swift/"),
            ("Cafe\u{301}.swift", ":(glob)Cafe??.swift :(exclude,literal)Cafe??.swift/")
        ] {
            let repository = try TemporaryGitRepository()
            let base = try repository.commitTree(contents: [(name, Data(Self.body.utf8))])
            let target = try repository.commitTree(contents: [(name, Data(Self.edited.utf8)), ("large.txt", large)])
            let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
            let executable = try Self.git(noting: log, in: repository)

            let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil).comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: .commit(target))
            )

            let context = "\(Array(name.utf8))"
            let file = try Self.file(name, in: comparison)
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 5, count: 1)], context)
            XCTAssertEqual(file.unifiedDiff?.components(separatedBy: "diff --git ").count, 2, context)
            let diffs = try Self.unifiedDiffs(in: log)
            XCTAssertEqual(diffs.count, 1, context + "\n" + diffs.joined(separator: "\n"))
            XCTAssertEqual(diffs.first?.hasSuffix(" \(base) \(target) -- \(pattern)"), true, context)
            XCTAssertEqual(diffs.first?.hasPrefix("-C \(repository.url.path) --no-literal-pathspecs diff "), true)
        }
    }

    /// `Café.swift`, renamed to `Moved/Café.swift` with a line added, and `Nést.swift`, renamed into a directory of
    /// its own name beside 257 new files there, took their patches from the whole comparison's diff. Each is now
    /// diffed by the glob pathspecs of its two paths, which select no file under a directory of either name, so none
    /// of those files needs leaving out, only the files under a directory named as either pattern reads.
    func testARenamedFileNamedOutsideASCIIIsDiffedByTheGlobPathspecsOfItsPaths() async throws {
        let body = (1 ... 24).map { "let value\($0) = \($0)\n" }.joined()
        let extra = "let extra1 = 1\nlet extra2 = 2\nlet extra3 = 3\n"
        let siblings = (1 ... 257).map { ("N\u{E9}st.swift/f\($0).dat", "data\n") }
        let repository = try TemporaryGitRepository()
        let base = try repository.commitTree([("Caf\u{E9}.swift", body), ("N\u{E9}st.swift", body)])
        let target = try repository.commitTree([
            ("Moved/Caf\u{E9}.swift", body + extra), ("N\u{E9}st.swift/Moved.swift", body + extra)
        ] + siblings)
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        let executable = try Self.git(noting: log, in: repository)

        let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil).comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        for (old, new) in [
            ("Caf\u{E9}.swift", "Moved/Caf\u{E9}.swift"),
            ("N\u{E9}st.swift", "N\u{E9}st.swift/Moved.swift")
        ] {
            let file = try Self.file(new, in: comparison)
            XCTAssertEqual(file.old.map { Array($0.path.utf8) }, Array(old.utf8))
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 25, count: 3)], file.unifiedDiff ?? "nil")
            XCTAssertEqual(file.unifiedDiff?.components(separatedBy: "diff --git ").count, 2)
        }
        let diffs = try Self.unifiedDiffs(in: log)
        XCTAssertEqual(diffs.filter { $0.hasSuffix(" --") }, [], diffs.joined(separator: "\n"))
        XCTAssertEqual(diffs.filter { $0.hasSuffix(
            " -- :(glob)Caf??.swift :(glob)Moved/Caf??.swift :(exclude,literal)Caf??.swift/"
                + " :(exclude,literal)Moved/Caf??.swift/"
        ) }.count, 1)
        XCTAssertEqual(diffs.filter { $0.hasSuffix(
            " -- :(glob)N??st.swift :(glob)N??st.swift/Moved.swift :(exclude,literal)N??st.swift/"
                + " :(exclude,literal)N??st.swift/Moved.swift/"
        ) }.count, 1)
    }

    /// A file whose name holds the glob characters `[`, `*`, `?` and `\\` beside an accent is selected by its glob
    /// pathspec, which escapes them, and keeps its edited line.
    func testAGlobPathspecEscapesTheGlobCharactersOfAPath() async throws {
        let name = "x[\u{E9}]*?\\.swift"
        XCTAssertEqual(GitPath.globPathspec(name), ":(glob)x\\[??]\\*\\?\\\\.swift")
        let repository = try TemporaryGitRepository()
        let base = try repository.commitTree([(name, Self.body), ("x[ab]cd\\.swift", Self.body)])
        let target = try repository.commitTree([(name, Self.edited), ("x[ab]cd\\.swift", Self.edited)])
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        let executable = try Self.git(noting: log, in: repository)

        let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil).comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        let file = try Self.file(name, in: comparison)
        XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 5, count: 1)], file.unifiedDiff ?? "nil")
        XCTAssertEqual(file.unifiedDiff?.components(separatedBy: "diff --git ").count, 2)
        XCTAssertEqual(try Self.unifiedDiffs(in: log).filter { $0.hasSuffix(" --") }, [])
    }

    /// A glob pathspec selects the paths of as many bytes that agree with its own wherever that is ASCII, and a
    /// change notes when one of them is another path the comparison changes, in any language.
    func testAChangeNotesWhenItsGlobPathspecSelectsAnotherChangedPath() {
        XCTAssertTrue(GitPath.globSelects("\u{E9}.swift", "ab.swift"))
        XCTAssertTrue(GitPath.globSelects("\u{E9}.swift", "\u{E8}.swift"))
        XCTAssertFalse(GitPath.globSelects("\u{E9}.swift", "a/.swift"))
        XCTAssertFalse(GitPath.globSelects("\u{E9}.swift", "e\u{301}.swift"))
        XCTAssertFalse(GitPath.globSelects("\u{E9}.swift", "\u{E9}.swiff"))
        let change = { (path: String) in
            GitRawChange(
                oldMode: "100644",
                newMode: "100644",
                oldObjectID: "1",
                newObjectID: "2",
                oldPath: path,
                newPath: path
            )
        }
        let listed = ["\u{E9}.swift", "ab.go", "\u{E9}/a.go", "xy/a.go", "Plain.swift"].map(change)
        let changes = GitRawDiff.notingSharedGlobPathspecs(in: Array(listed.prefix(3)) + [listed[4]], listed: listed)
        XCTAssertEqual(changes.map(\.sharesGlobPathspec), [false, false, true, false])
    }

    /// A renamed file names each path outside ASCII by its glob pathspec, with the directory named as its pattern
    /// reads left out, and each path in ASCII literally, with its directory or the changed paths there left out.
    /// Where a changed path to leave out is itself outside ASCII, it diffs the whole comparison, and so do the
    /// arguments a host gets for any path outside ASCII.
    func testARenameNamesEachPathOutsideASCIIByItsGlobPathspec() throws {
        XCTAssertEqual(
            Command.renamePathspecs(oldPath: "A.swift", newPath: "\u{E9}.swift", changedPaths: []),
            [":(literal)A.swift", ":(glob)??.swift", ":(exclude,literal)A.swift/", ":(exclude,literal)??.swift/"]
        )
        XCTAssertEqual(
            Command.renamePathspecs(
                oldPath: "Nest.swift",
                newPath: "Nest.swift/Mov\u{E9}d.swift",
                changedPaths: ["Nest.swift/f1.dat", "Other.swift"]
            ),
            [
                ":(literal)Nest.swift", ":(glob)Nest.swift/Mov??d.swift", ":(exclude,literal)Nest.swift/f1.dat",
                ":(exclude,literal)Nest.swift/Mov??d.swift/"
            ]
        )
        XCTAssertNil(Command.renamePathspecs(
            oldPath: "Nest.swift",
            newPath: "Nest.swift/Moved.swift",
            changedPaths: ["Nest.swift/f\u{E9}.dat"]
        ))
        XCTAssertEqual(
            Command.renamePathspecs(
                oldPath: "N\u{E9}st.swift",
                newPath: "N\u{E9}st.swift/Moved.swift",
                changedPaths: ["N\u{E9}st.swift/f\u{E9}.dat"]
            ),
            [
                ":(glob)N??st.swift", ":(glob)N??st.swift/Moved.swift", ":(exclude,literal)N??st.swift/",
                ":(exclude,literal)N??st.swift/Moved.swift/"
            ]
        )
        let whole = ["--no-literal-pathspecs", "diff"] + Command.options + ["--find-renames", "1111", "2222", "--"]
        XCTAssertEqual(
            try Command.renameArguments(
                base: .commit("1111"),
                target: .commit("2222"),
                oldPath: "A.swift",
                newPath: "\u{E9}.swift"
            ),
            whole
        )
    }

    /// The whole comparison's diff held a patch of several megabytes beside the patches of the files that needed it,
    /// and was held whole while each kept its own. Read in chunks that end anywhere, in a line, in a header or in the
    /// `diff --git ` that starts a patch, it now keeps only the patches that name those files, including one without
    /// hunks, and holds little more than them while it reads.
    func testTheWholeComparisonsDiffKeepsOnlyThePatchesOfItsFilesAsItArrives() {
        let large = "diff --git a/large.txt b/large.txt\nnew file mode 100644\nindex 0000000..1111111\n"
            + "--- /dev/null\n+++ b/large.txt\n@@ -0,0 +1,60000 @@\n"
            + (0 ..< 60000).map { "+line \($0) of a large text file\n" }.joined()
        let own = "diff --git \"a/caf\\303\\251.swift\" \"b/caf\\303\\251.swift\"\nindex 1111111..2222222 100644\n"
            + "--- \"a/caf\\303\\251.swift\"\n+++ \"b/caf\\303\\251.swift\"\n@@ -5 +5 @@\n-let value5 = 5\n"
            + "+let value5 = 50\n"
        let mode = "diff --git \"a/\\303\\251.swift\" \"b/\\303\\251.swift\"\nold mode 100644\nnew mode 100755\n"
        let plain = "diff --git a/Plain.swift b/Plain.swift\nindex 1111111..2222222 100644\n--- a/Plain.swift\n"
            + "+++ b/Plain.swift\n@@ -1 +1 @@\n-let a = 1\n+let a = 2\n"
        let output = Data((large + own + plain + mode).utf8)
        let paths = ["caf\u{E9}.swift", "\u{E9}.swift"]

        for size in [5, 65536] {
            let collector = GitWholeDiffCollector(paths: paths)
            var peak = 0
            for offset in stride(from: 0, to: output.count, by: size) {
                collector.consume(output.subdata(in: offset ..< min(offset + size, output.count)))
                peak = max(peak, collector.retainedByteCount)
            }
            let whole = collector.finish()

            XCTAssertEqual(whole.patch(path: paths[0], oldPath: nil), Data(own.utf8), "\(size)")
            XCTAssertEqual(whole.patch(path: paths[1], oldPath: nil), Data(mode.utf8), "\(size)")
            for path in paths {
                XCTAssertEqual(
                    whole.patch(path: path, oldPath: nil),
                    GitWholeDiff(output).patch(path: path, oldPath: nil)
                )
            }
            XCTAssertEqual(whole.patch(path: "Plain.swift", oldPath: nil), Data(), "\(size)")
            XCTAssertEqual(whole.patch(path: "large.txt", oldPath: nil), Data(), "\(size)")
            XCTAssertLessThan(peak, own.utf8.count + mode.utf8.count + 256, "\(size)")
        }
    }
}
