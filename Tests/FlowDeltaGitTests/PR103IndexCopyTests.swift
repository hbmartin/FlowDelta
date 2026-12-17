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

    /// The `sharedindex.<hash>` files in a directory.
    private static func sharedIndexes(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("sharedindex.") }
            .sorted()
    }

    /// A git that runs `/usr/bin/git`, and restages `Edited.swift` with a line more, writing a new shared index and
    /// so removing the others, as another process staging files would: right after the first
    /// `rev-parse --shared-index-path`, and right before the first `update-index --no-split-index`, or after every
    /// `rev-parse --shared-index-path` when `always`.
    private static func git(
        restagingAroundTheCopyIn repository: TemporaryGitRepository,
        always: Bool = false
    ) throws -> URL {
        let gitDirectory = repository.url.appendingPathComponent(".git").path
        return try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        restage() {
            if \(always ? "printf x >> '\(gitDirectory)/flowdelta-probes'" :
            "mkdir '\(gitDirectory)'/\"$1\" 2>/dev/null"); then
                (unset GIT_INDEX_FILE; cd '\(repository.url.path)' && printf 'let later = 1\\n' >> Edited.swift \
                    && /usr/bin/git -c splitIndex.maxPercentChange=0 add Edited.swift) >&2 || exit 99
            fi
        }
        case " $* " in
        *" update-index --no-split-index "*) restage flowdelta-flatten ;;
        esac
        /usr/bin/git "$@"
        status=$?
        case " $* " in
        *" --shared-index-path "*) restage flowdelta-probe ;;
        esac
        exit $status
        """)
    }

    /// With `splitIndex.sharedIndexExpire=now`, git removes every other shared index as soon as it writes a new one.
    /// The capture named the shared index before it copied the index, so a file staged between the two left the copy
    /// naming another one, and a file staged again before the copy was flattened removed that one too: git exited
    /// with status 128. The capture now names the shared index the copy itself names, copies it beside the copy, and
    /// takes the copy again when that shared index is gone, here once.
    func testACopyRacingAProcessThatStagesFilesIsTakenAgain() async throws {
        let repository = try Self.splitRepository()
        let gitDirectory = repository.url.appendingPathComponent(".git", isDirectory: true)
        let provider = try GitCLIRevisionProvider(
            executableURL: Self.git(restagingAroundTheCopyIn: repository),
            environment: nil
        )

        let comparison = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )

        XCTAssertTrue(FileManager.default
            .fileExists(atPath: gitDirectory.appendingPathComponent("flowdelta-probe").path))
        XCTAssertTrue(FileManager.default
            .fileExists(atPath: gitDirectory.appendingPathComponent("flowdelta-flatten").path))
        XCTAssertEqual(comparison.files.map(\.path), ["Edited.swift", "Value.swift"])
        for file in comparison.files {
            XCTAssertEqual(try Self.newLines(file), [DiffLineSpan(start: 13, count: 1)], file.unifiedDiff ?? "nil")
        }
        XCTAssertNoThrow(try repository.git(["status", "--porcelain"]))
    }

    /// A sparse index, which `git sparse-checkout set --sparse-index` writes, is never split, and git refuses to read
    /// one with `core.splitIndex` on, so asking which shared index the copy named failed with status 128, and so did
    /// every comparison with the index or the working tree. A sparse index is now copied as it is, and the
    /// repository's index stays sparse.
    func testASparseIndexIsCopiedAsItIs() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write(Self.body, to: "Sources/Value.swift")
        try repository.write(Self.body, to: "Other/Hidden.swift")
        try repository.commit("base")
        let sparse = try? repository.git(["sparse-checkout", "set", "--cone", "--sparse-index", "Sources"])
            .appending(repository.git(["ls-files", "--sparse"]))
        try XCTSkipUnless(sparse?.contains("Other/\n") == true, "This git writes no sparse index")
        try repository.write(Self.body + "let staged = 1\n", to: "Sources/Value.swift")
        try repository.git(["add", "Sources/Value.swift"])
        try repository.write(Self.body + "let staged = 1\nlet unstaged = 2\n", to: "Sources/Value.swift")

        for (base, target, lines) in [
            (RevisionEndpoint.commit("HEAD"), RevisionEndpoint.index, DiffLineSpan(start: 13, count: 1)),
            (.commit("HEAD"), .workingTree, DiffLineSpan(start: 13, count: 2)),
            (.index, .workingTree, DiffLineSpan(start: 14, count: 1))
        ] {
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: base, target: target)
            )

            XCTAssertEqual(comparison.files.map(\.path), ["Sources/Value.swift"], "\(base) to \(target)")
            XCTAssertEqual(try Self.newLines(comparison.files.first), [lines], "\(base) to \(target)")
        }
        XCTAssertTrue(try repository.git(["ls-files", "--sparse"]).contains("Other/\n"))
    }

    /// A repository with `Value.swift` staged in a split index, whose shared indexes expire as soon as git writes
    /// another, and `Edited.swift` as committed.
    private static func splitRepository() throws -> TemporaryGitRepository {
        let repository = try TemporaryGitRepository()
        try repository.git(["config", "core.splitIndex", "true"])
        try repository.git(["config", "splitIndex.sharedIndexExpire", "now"])
        try repository.write(Self.body, to: "Value.swift")
        try repository.write(Self.body.replacingOccurrences(of: "value", with: "edited"), to: "Edited.swift")
        try repository.commit("base")
        try repository.write(Self.body + "let staged = 1\n", to: "Value.swift")
        try repository.git(["add", "Value.swift"])
        let shared = try sharedIndexes(in: repository.url.appendingPathComponent(".git", isDirectory: true))
        XCTAssertEqual(shared.count, 1, "The index is split")
        return repository
    }

    /// When another process removes the shared index of every copy, the copy is taken `maximumAttempts` times and
    /// the comparison fails saying so, with the last reason. Each attempt asks which shared index the original names,
    /// then the copy.
    func testACopyWhoseSharedIndexIsAlwaysRemovedFailsAfterItsAttempts() async throws {
        let repository = try Self.splitRepository()
        let provider = try GitCLIRevisionProvider(
            executableURL: Self.git(restagingAroundTheCopyIn: repository, always: true),
            environment: nil
        )
        do {
            _ = try await provider.comparison(
                repositoryURL: repository.url,
                spec: RevisionSpec(base: .commit("HEAD"), target: .index)
            )
            XCTFail("Expected the copy of the index to fail")
        } catch let error as GitIndexCopyError {
            XCTAssertEqual(error.attempts, GitIndexCopy.maximumAttempts)
            XCTAssertTrue(error.description.hasPrefix("Could not copy the index in 3 attempts"), error.description)
            XCTAssertTrue(error.description.contains("sharedindex."), error.description)
        }

        let probes = try String(
            contentsOf: repository.url.appendingPathComponent(".git/flowdelta-probes"),
            encoding: .utf8
        )
        XCTAssertEqual(probes, String(repeating: "xx", count: GitIndexCopy.maximumAttempts))
    }
}
