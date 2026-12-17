import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #108 for the Go modules of files named outside ASCII: each file finds the `go.mod` of
/// its own directory's spelling, byte for byte, even when the directory's name holds a line separator or a newline.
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

    /// Whether the system git is at least `major.minor`.
    private static func gitIsAtLeast(_ major: Int, _ minor: Int, in repository: TemporaryGitRepository) throws -> Bool {
        let version = try repository.git(["--version"])
        let numbers = version.split(separator: " ").dropFirst(2).first?.split(separator: ".").prefix(2)
            .compactMap { Int($0) } ?? []
        return numbers.count == 2 && (numbers[0], numbers[1]) >= (major, minor)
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

    /// A directory whose name is outside ASCII and holds a line separator, U+2028, which a Swift string reads as a
    /// newline, was taken for one that cannot be asked for on `cat-file`'s standard input, so its package had no
    /// import path. Git reads that input by its newline bytes, so the separator is asked for as it is.
    func testADirectoryNamedWithALineSeparatorHasItsModule() async throws {
        let directory = Self.precomposed + "\u{2028}x"
        let comparison = try await Self.comparison(of: [
            (directory + "/go.mod", "module example.com/caf\n\ngo 1.22\n"),
            (directory + "/sub/value.go", "package sub\n\nfunc A() {}\n")
        ])

        let file = try Self.file(directory + "/sub/value.go", in: comparison)
        XCTAssertEqual(file.old?.goPackageImportPath, "example.com/caf/sub")
        XCTAssertEqual(file.new?.goPackageImportPath, "example.com/caf/sub")
        XCTAssertEqual(
            file.unifiedDiff?.components(separatedBy: "\n+func B() {}\n").count,
            2,
            file.unifiedDiff ?? "nil"
        )
    }

    /// A directory whose name is outside ASCII and holds a newline could not be asked for on `cat-file`'s standard
    /// input, whose requests end with one, so its package had no import path. A git that reads `-Z` is now asked with
    /// requests that end with a NUL.
    func testADirectoryNamedWithANewlineHasItsModuleWhereGitReadsNULTerminatedRequests() async throws {
        let repository = try TemporaryGitRepository()
        try XCTSkipUnless(Self.gitIsAtLeast(2, 43, in: repository), "`cat-file -Z` needs git 2.43")
        let directory = Self.precomposed + "\nx"
        let files = [
            (directory + "/go.mod", "module example.com/caf\n\ngo 1.22\n"),
            (directory + "/sub/value.go", "package sub\n\nfunc A() {}\n")
        ]
        let comparison = try await Self.comparison(of: files, in: repository)

        let file = try Self.file(directory + "/sub/value.go", in: comparison)
        XCTAssertEqual(file.old?.goPackageImportPath, "example.com/caf/sub")
        XCTAssertEqual(file.new?.goPackageImportPath, "example.com/caf/sub")
        XCTAssertEqual(
            file.unifiedDiff?.components(separatedBy: "\n+func B() {}\n").count,
            2,
            file.unifiedDiff ?? "nil"
        )
    }

    /// A git older than 2.43 cannot read `cat-file` requests that end with a NUL, so it is asked with requests that end
    /// with a newline: a directory whose name holds a line separator still has its module, and one whose name holds a
    /// newline has none.
    func testAGitOlderThanTwoFortyThreeIsAskedWithRequestsThatEndWithANewline() async throws {
        let repository = try TemporaryGitRepository()
        let log = repository.url.appendingPathComponent(".git/flowdelta-runs")
        let executable = try repository.executable(named: ".git/flowdelta-git", script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case " $* " in
        *" --version "*) echo 'git version 2.42.0' ;;
        *) exec /usr/bin/git "$@" ;;
        esac
        """)
        let separated = Self.precomposed + "\u{2028}x"
        let broken = Self.decomposed + "\nx"
        let files = [
            (separated + "/go.mod", "module example.com/separated\n\ngo 1.22\n"),
            (separated + "/value.go", "package separated\n\nfunc A() {}\n"),
            (broken + "/go.mod", "module example.com/broken\n\ngo 1.22\n"),
            (broken + "/value.go", "package broken\n\nfunc A() {}\n")
        ]
        let comparison = try await Self.comparison(of: files, in: repository, executableURL: executable)

        XCTAssertEqual(
            try Self.file(separated + "/value.go", in: comparison).new?.goPackageImportPath,
            "example.com/separated"
        )
        XCTAssertNil(try Self.file(broken + "/value.go", in: comparison).new?.goPackageImportPath)
        let runs = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(runs.contains("cat-file --batch-check\n"), runs)
        XCTAssertFalse(runs.contains(" -Z"), runs)
    }
}
