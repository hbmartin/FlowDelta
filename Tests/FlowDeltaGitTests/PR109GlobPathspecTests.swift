import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #109 for glob pathspecs: git compares a pattern with a path literally before it
/// matches its wildcards, so the glob of a path outside ASCII also selects a path that reads as the pattern does and
/// the files under a directory of that name, and the changes whose globs could select another changed path are found
/// once the limit on changed files has passed, without comparing each glob with every path.
final class PR109GlobPathspecTests: XCTestCase {
    /// Thirty-one lines, and the same with a thirty-second.
    private static let body = (1 ... 31).map { "let value\($0) = \($0)\n" }.joined()
    private static let longer = body + "let extra = 32\n"

    /// A git that runs `/usr/bin/git` and notes the arguments of each of its runs, a line apiece, in `log`. The
    /// pathspecs of each run that start with one of `dropping` are left out.
    private static func git(
        noting log: URL,
        dropping: [String] = [],
        in repository: TemporaryGitRepository
    ) throws -> URL {
        let cases = dropping.map { "    '\($0)'*) ;;\n" }.joined()
        return try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        for argument do
            shift
            case $argument in
        \(cases)    *) set -- "$@" "$argument" ;;
            esac
        done
        exec /usr/bin/git "$@"
        """)
    }

    /// The unified diffs `log` noted, each as its arguments.
    private static func unifiedDiffs(in log: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: log.path) else { return [] }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
            .filter { $0.contains(" -U0 ") }
    }

    /// The file of `comparison` at `path`, byte for byte.
    private static func file(_ path: String, in comparison: RevisionComparison) throws -> FileComparison {
        try XCTUnwrap(comparison.files.first { $0.path.utf8.elementsEqual(path.utf8) }, "\(Array(path.utf8))")
    }

    /// The base and target lines of each hunk of a file's diff.
    private static func lines(_ file: FileComparison) throws -> [[DiffLineSpan]] {
        let patches = try UnifiedDiffParser().parse(XCTUnwrap(file.unifiedDiff))
        return UnifiedFilePatch.hunks(in: patches, oldPath: file.old?.path ?? file.path, newPath: file.path)
            .map { [$0.oldLines, $0.newLines] }
    }

    /// The CPU time this process has run for, in seconds, on all of its threads.
    private static func processTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    /// A change of `oldPath` to `newPath`, either of which can be missing.
    private static func change(_ oldPath: String?, _ newPath: String?) -> GitRawChange {
        GitRawChange(
            oldMode: oldPath == nil ? "000000" : "100644",
            newMode: newPath == nil ? "000000" : "100644",
            oldObjectID: fakeObjectA,
            newObjectID: fakeObjectB,
            oldPath: oldPath,
            newPath: newPath
        )
    }

    /// Asserts that `comparison` moved `child` unchanged to `Moved.swift` and added `name` with 32 lines.
    private static func assertMovedChild(
        _ child: String,
        andAdded name: String,
        in comparison: RevisionComparison,
        _ context: String
    ) throws {
        XCTAssertEqual(comparison.files.count, 2, context)
        let added = try file(name, in: comparison)
        XCTAssertNil(added.old, context)
        XCTAssertEqual(
            try lines(added),
            [[DiffLineSpan(start: 0, count: 0), DiffLineSpan(start: 1, count: 32)]],
            context + "\n" + (added.unifiedDiff ?? "nil")
        )
        XCTAssertEqual(added.unifiedDiff?.components(separatedBy: "diff --git ").count, 2, context)
        let moved = try file("Moved.swift", in: comparison)
        XCTAssertEqual(moved.old.map { Array($0.path.utf8) }, Array(child.utf8), context)
        XCTAssertEqual(try lines(moved), [], context + "\n" + (moved.unifiedDiff ?? "nil"))
    }

    /// `Caf??.swift/Child.swift`, in a directory named as the glob pattern of `Café.swift` reads, moved unchanged to
    /// `Moved.swift`, and `Café.swift` was added with the child's lines and one more. Git's diff of the whole
    /// comparison reports the rename and the addition, but the glob pathspec `:(glob)Caf??.swift` also selected the
    /// child, since git compares a pattern with a path's leading directories literally, so git paired the child with
    /// `Café.swift`, whose diff held only its last line. That directory is now left out of the file's diff, and
    /// `Café.swift` is added whole, with either spelling of its accent, to a commit or to the index.
    func testAnAddedFileIsNotPairedWithAFileUnderADirectoryNamedAsItsGlobPattern() async throws {
        for (name, pattern) in [("Caf\u{E9}.swift", "Caf??.swift"), ("Cafe\u{301}.swift", "Cafe??.swift")] {
            let repository = try TemporaryGitRepository()
            let child = pattern + "/Child.swift"
            let base = try repository.commitTree([(child, Self.body)])
            let target = try repository.commitTree([("Moved.swift", Self.body), (name, Self.longer)])
            let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
            let executable = try Self.git(noting: log, in: repository)

            for endpoint in [RevisionEndpoint.commit(target), .index] {
                let context = "\(Array(name.utf8)) to \(endpoint)"
                try? FileManager.default.removeItem(at: log)
                let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil)
                    .comparison(
                        repositoryURL: repository.url,
                        spec: RevisionSpec(base: .commit(base), target: endpoint)
                    )

                try Self.assertMovedChild(child, andAdded: name, in: comparison, context)
                let diffs = try Self.unifiedDiffs(in: log)
                XCTAssertEqual(diffs.filter { $0.hasSuffix(" --") }, [], context)
                XCTAssertEqual(
                    diffs.filter { $0.hasSuffix(" -- :(glob)\(pattern) :(exclude,literal)\(pattern)/") }.count,
                    1,
                    context + "\n" + diffs.joined(separator: "\n")
                )
            }
        }
    }

    /// A git that ignores the pathspecs that leave files out pairs `Café.swift`, in its diff by glob pathspec, with
    /// `Caf??.swift/Child.swift`, as the comparison did not. The diff is checked against the change git listed, and
    /// the file takes its patch from the whole comparison's diff instead.
    func testADiffByGlobPathspecThatPairsAFileOtherwiseFallsBackToTheWholeComparison() async throws {
        let name = "Caf\u{E9}.swift"
        let child = "Caf??.swift/Child.swift"
        let repository = try TemporaryGitRepository()
        let base = try repository.commitTree([(child, Self.body)])
        let target = try repository.commitTree([("Moved.swift", Self.body), (name, Self.longer)])
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        let executable = try Self.git(noting: log, dropping: [":(exclude"], in: repository)

        let comparison = try await GitCLIRevisionProvider(executableURL: executable, environment: nil).comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        try Self.assertMovedChild(child, andAdded: name, in: comparison, "")
        let diffs = try Self.unifiedDiffs(in: log)
        XCTAssertEqual(diffs.filter { $0.hasSuffix(" --") }.count, 1, diffs.joined(separator: "\n"))
    }

    /// `a*é.swift` was deleted while `Src.swift`, whose lines are the deleted file's and one more, moved unchanged
    /// to `a\*??.swift`, the very characters of the deleted file's glob pattern. Git selects a path that reads as a
    /// pattern does, so the deleted file's diff by its glob paired it with `a\*??.swift`, and held one line. The
    /// change now notes that its glob selects another changed path, and the file is deleted whole.
    func testADeletedFileIsNotPairedWithAFileNamedAsItsGlobPattern() async throws {
        let name = "a*\u{E9}.swift"
        let pattern = "a\\*??.swift"
        let repository = try TemporaryGitRepository()
        let base = try repository.commitTree([(name, Self.body), ("Src.swift", Self.longer)])
        let target = try repository.commitTree([(pattern, Self.longer)])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit(base), target: .commit(target))
        )

        XCTAssertEqual(comparison.files.count, 2)
        let deleted = try Self.file(name, in: comparison)
        XCTAssertNil(deleted.new)
        XCTAssertEqual(
            try Self.lines(deleted),
            [[DiffLineSpan(start: 1, count: 31), DiffLineSpan(start: 0, count: 0)]],
            deleted.unifiedDiff ?? "nil"
        )
        let moved = try Self.file(pattern, in: comparison)
        XCTAssertEqual(moved.old?.path, "Src.swift")
        XCTAssertEqual(try Self.lines(moved), [])
    }

    /// The glob of a path outside ASCII selects a path that reads as its pattern does, and the files under a
    /// directory of that name. The diff leaves out that directory unless one of the change's own paths lies there,
    /// so a change notes only the paths there that it does not leave out.
    func testAChangeNotesThePathsItsGlobSelectsLiterally() throws {
        let cafe = "Caf\u{E9}.swift"
        let escaped = "a*\u{E9}.swift"
        let cases: [(change: GitRawChange, others: [String?], shares: Bool)] = [
            (Self.change(cafe, cafe), ["Caf??.swift/Child.swift"], false),
            (Self.change(cafe, "Caf??.swift/Moved.swift"), ["Caf??.swift/Child.swift"], true),
            (Self.change(cafe, "Caf??.swift/Moved.swift"), ["Caf??.swiftx/Child.swift"], false),
            (Self.change(cafe, "Caf??.swift/Moved.swift"), [], false),
            (Self.change(escaped, nil), ["a\\*??.swift"], true),
            (Self.change(escaped, nil), ["a\\*??.swift/Child.swift"], false),
            (Self.change(escaped, nil), ["a\\*??.swif"], false),
            (Self.change(escaped, "a\\*??.swift"), [], false)
        ]
        for (index, entry) in cases.enumerated() {
            let listed = [entry.change] + entry.others.map { Self.change(nil, $0) }
            let noted = GitRawDiff.notingSharedGlobPathspecs(in: [entry.change], listed: listed)
            XCTAssertEqual(noted.map(\.sharesGlobPathspec), [entry.shares], "case \(index)")
        }

        let plan = GitComparisonPlan(
            base: .commit("1111"),
            target: .commit("2222"),
            topLevel: URL(fileURLWithPath: "/"),
            workingTree: nil
        )
        let options = ["diff"] + GitUnifiedDiffCommand.options + ["--find-renames", "1111", "2222", "--"]
        XCTAssertEqual(
            try plan.diffCommand(for: Self.change(cafe, cafe)),
            .paths(["--no-literal-pathspecs"] + options + [":(glob)Caf??.swift", ":(exclude,literal)Caf??.swift/"])
        )
        XCTAssertEqual(
            try plan.diffCommand(for: Self.change(cafe, "Caf??.swift/Moved.swift")),
            .paths(["--no-literal-pathspecs"] + options + [
                ":(glob)Caf??.swift", ":(literal)Caf??.swift/Moved.swift", ":(exclude,literal)Caf??.swift/Moved.swift/"
            ])
        )
        XCTAssertEqual(
            try plan.diffCommand(for: Self.change(cafe, "Moved/\u{E8}.swift")),
            .paths(["--no-literal-pathspecs"] + options + [
                ":(glob)Caf??.swift", ":(glob)Moved/??.swift", ":(exclude,literal)Caf??.swift/",
                ":(exclude,literal)Moved/??.swift/"
            ])
        )
    }

    /// Two thousand files named outside ASCII, each of as many bytes, were added. Before the comparison was refused
    /// for changing more than 500 files, the glob of each was compared with every other path, which took seconds. The
    /// limit now applies first, and no unified diff runs.
    func testTheChangedFileLimitAppliesBeforeAnyGlobIsCompared() async throws {
        let names = (1 ... 2000).map { number in
            let digits = String(number)
            return "Caf\u{E9}" + String(repeating: "0", count: 4 - digits.count) + digits + ".swift"
        }
        let repository = try TemporaryGitRepository()
        let base = try repository.commitTree([])
        let target = try repository.commitTree(names.map { ($0, "let value = 1\n") })
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        let executable = try Self.git(noting: log, in: repository)

        let start = Self.processTime()
        do {
            _ = try await GitCLIRevisionProvider(executableURL: executable, environment: nil).comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit(base), target: .commit(target))
            )
            XCTFail("Expected the changed-file limit")
        } catch let error as GitRevisionProviderError {
            XCTAssertEqual(error, .changedFileLimitExceeded(limit: 500, actual: 2000))
        }
        let seconds = Self.processTime() - start

        XCTAssertLessThan(seconds, 1, "\(seconds) seconds of CPU time")
        XCTAssertEqual(try Self.unifiedDiffs(in: log), [])
    }

    /// Within the limit, a comparison can still list many more paths, in languages FlowDelta does not read, that git
    /// can pair with any file. Each glob was compared with every path of as many bytes, so the work grew with the
    /// product of the changes and the paths. It now grows about as they do: sixteen times as many of each take
    /// about sixteen times as long, and well under the 256 times the product would.
    func testFindingTheGlobsThatSelectAnotherPathGrowsAboutAsThePathsDo() {
        /// The changes and listed paths of a comparison of `size` files named outside ASCII, beside four times as
        /// many other paths of as many bytes, none of which a glob selects.
        func scan(_ size: Int) -> () -> Void {
            let names = (0 ..< size).map { "Caf\u{E9}/" + String(String($0 + 100_000).dropFirst()) }
            let changes = names.map { Self.change($0 + ".swift", $0 + ".swift") }
            let others = names.flatMap { name in ["x", "y", "z", "w"].map { Self.change(nil, name + ".\($0)wift") } }
            let listed = changes + others
            return {
                let noted = GitRawDiff.notingSharedGlobPathspecs(in: changes, listed: listed)
                XCTAssertFalse(noted.contains(where: \.sharesGlobPathspec))
            }
        }
        func fastest(_ size: Int) -> Double {
            let work = scan(size)
            work()
            return (0 ..< 5).map { _ in
                let start = Self.threadTime()
                work()
                return Self.threadTime() - start
            }.min() ?? 0
        }
        let small = fastest(32)
        let growth = fastest(32 * 16) / max(small, 1e-6)

        XCTAssertLessThan(growth, 64, "\(growth) times as long")
    }

    /// The CPU time the calling thread has run for, in seconds.
    private static func threadTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    /// The changes noted as sharing their glob pathspecs are those a comparison of each glob with every listed path
    /// finds, over paths made of ASCII, accents, slashes and the characters a glob escapes.
    func testFindingTheGlobsThatSelectAnotherPathAgreesWithComparingEveryPath() {
        let parts = ["a", "b", "/", "?", "*", "\\", "[", "\u{E9}", "\u{E8}", "e\u{301}", "??"]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        func path() -> String {
            (0 ..< 1 + next(5)).map { _ in parts[next(parts.count)] }.joined()
        }
        for round in 0 ..< 40 {
            let listed = (0 ..< 40).map { _ in
                switch next(3) {
                case 0: Self.change(nil, path())
                case 1: Self.change(path(), nil)
                default: Self.change(path(), path())
                }
            }
            let noted = GitRawDiff.notingSharedGlobPathspecs(in: listed, listed: listed)
            for (change, result) in zip(listed, noted) {
                XCTAssertEqual(
                    result.sharesGlobPathspec,
                    Self.sharesGlobPathspec(change, listed: listed),
                    "round \(round): \(change.pathArguments.map { Array($0.utf8) })"
                )
            }
        }
    }

    /// Whether the glob of one of the paths of `change` outside ASCII selects another path of `listed`, found by
    /// comparing it with every path: one of as many bytes that agrees with it, one that reads as its pattern does,
    /// or one under a directory of that name when one of the change's own paths lies there too.
    private static func sharesGlobPathspec(_ change: GitRawChange, listed: [GitRawChange]) -> Bool {
        let own = change.pathArguments.map { Array($0.utf8) }
        let paths = listed.flatMap { [$0.oldPath, $0.newPath].compactMap(\.self) }.map { Array($0.utf8) }
        return change.pathArguments.filter { !GitPath.isASCII($0) }.contains { path in
            let pattern = Array(GitPath.globPathspec(path).utf8.dropFirst(":(glob)".utf8.count))
            let directory = pattern + [UInt8(ascii: "/")]
            let holdsOwn = own.contains { $0.starts(with: directory) }
            return paths.contains { other in
                guard !own.contains(other) else { return false }
                return GitPath.globSelects(Array(path.utf8), other) || other == pattern
                    || (holdsOwn && other.starts(with: directory))
            }
        }
    }
}
