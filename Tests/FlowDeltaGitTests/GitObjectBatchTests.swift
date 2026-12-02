import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

final class GitObjectBatchTests: XCTestCase {
    func testCancellingCatFileBatchTerminatesGit() async throws {
        let repository = try TemporaryGitRepository()
        let started = repository.url.appendingPathComponent("cat-file-started")
        let executable = try repository.executable(named: "batch-git", script: fakeGit(catFile: """
        : > '\(started.path)'
        exec /bin/sleep 60
        """))

        let comparison = Task {
            try await GitCLIRevisionProvider(executableURL: executable).comparison(
                repositoryURL: repository.url,
                base: "HEAD^",
                target: "HEAD"
            )
        }
        try await waitUntil { FileManager.default.fileExists(atPath: started.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path), "cat-file never started")
        let clock = ContinuousClock()
        let cancelled = clock.now
        comparison.cancel()

        do {
            _ = try await comparison.value
            XCTFail("Expected the cancelled comparison to throw")
        } catch is CancellationError {
            XCTAssertLessThan(clock.now - cancelled, .seconds(10), "cat-file kept running after cancellation")
        }
    }

    func testBlobLimitCheckedFromBatchHeader() async throws {
        let repository = try TemporaryGitRepository()
        let pidFile = repository.url.appendingPathComponent("cat-file-pid")
        // The header promises a body that never arrives, so only a check of the header can finish the comparison.
        let executable = try repository.executable(named: "huge-git", script: fakeGit(catFile: """
        echo $$ > '\(pidFile.path)'
        printf '%s blob 999999999\\n' '\(fakeObjectA)'
        exec /bin/sleep 60
        """))

        let comparison = Task {
            try await GitCLIRevisionProvider(executableURL: executable).comparison(
                repositoryURL: repository.url,
                base: "HEAD^",
                target: "HEAD"
            )
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            comparison.cancel()
        }
        defer { watchdog.cancel() }

        do {
            _ = try await comparison.value
            XCTFail("Expected the blob limit")
        } catch let error as GitRevisionProviderError {
            XCTAssertEqual(
                error,
                .blobLimitExceeded(
                    path: "Value.swift",
                    limit: AnalysisLimits.default.maximumBlobBytes,
                    actual: 999_999_999
                )
            )
        }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertNotEqual(kill(pid, 0), 0, "cat-file was not terminated and reaped")
    }

    func testBatchWritesMoreInputThanAPipeHoldsWhileDrainingOutput() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// shared\n", to: "Value.swift")
        try repository.commit("base")
        let blob = try repository.objectID("HEAD:Value.swift")
        let requests = (0 ..< 4000).map { GitBlobRequest(objectID: blob, path: "Value\($0).swift") }
        let batch = GitObjectBatch(
            runner: GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil),
            repositoryURL: repository.url
        )

        let texts = try await batch.texts(for: requests, limit: 1024)

        XCTAssertEqual(texts.count, 4000)
        XCTAssertTrue(texts.allSatisfy { $0 == "// shared\n" })
        let none = try await batch.texts(for: [], limit: 1024)
        XCTAssertEqual(none, [])
    }

    func testBatchSurvivesGitExitingBeforeReadingItsInput() async throws {
        let repository = try TemporaryGitRepository()
        // Exiting without reading leaves more input than a pipe holds unwritten, so the writer meets a broken pipe,
        // which must not raise SIGPIPE in this process.
        let executable = try repository.executable(named: "deaf-git", script: "#!/bin/sh\nexit 0\n")
        let requests = (0 ..< 4000).map { GitBlobRequest(objectID: fakeObjectA, path: "Value\($0).swift") }
        let batch = GitObjectBatch(
            runner: GitCommandRunner(executableURL: executable, environment: nil),
            repositoryURL: repository.url
        )

        do {
            _ = try await batch.texts(for: requests, limit: 1024)
            XCTFail("Expected the batch to end early")
        } catch let error as GitRevisionProviderError {
            XCTAssertEqual(
                error,
                .gitFailed(arguments: ["cat-file", "--batch"], status: 0, message: "Output ended before Value0.swift")
            )
        }
    }

    func testBatchRejectsMissingTruncatedAndNonUTF8Objects() async throws {
        let repository = try TemporaryGitRepository()
        let cases: [(String, GitRevisionProviderError)] = [
            (
                "printf '%s missing\\n' '\(fakeObjectA)'",
                .gitFailed(
                    arguments: ["cat-file", "--batch"],
                    status: 0,
                    message: "\(fakeObjectA) missing for Value.swift"
                )
            ),
            (
                "printf '%s blob 5\\nab' '\(fakeObjectA)'",
                .gitFailed(arguments: ["cat-file", "--batch"], status: 0, message: "Output ended before Value.swift")
            ),
            (
                "printf 'garbage\\n'",
                .gitFailed(arguments: ["cat-file", "--batch"], status: 0, message: "Malformed object header: garbage")
            ),
            (
                "printf '%s blob 1\\nxy' '\(fakeObjectA)'",
                .gitFailed(
                    arguments: ["cat-file", "--batch"],
                    status: 0,
                    message: "Malformed object body for Value.swift"
                )
            ),
            ("printf '%s blob 1\\n\\377\\n' '\(fakeObjectA)'", .invalidUTF8(context: "Value.swift"))
        ]
        for (index, (catFile, expected)) in cases.enumerated() {
            let executable = try repository.executable(named: "bad-git-\(index)", script: fakeGit(catFile: catFile))
            do {
                _ = try await GitCLIRevisionProvider(executableURL: executable).comparison(
                    repositoryURL: repository.url,
                    base: "HEAD^",
                    target: "HEAD"
                )
                XCTFail("Expected \(expected)")
            } catch let error as GitRevisionProviderError {
                XCTAssertEqual(error, expected)
            }
        }
    }

    func testMalformedRawChangesAreRejected() async throws {
        let repository = try TemporaryGitRepository()
        let records = [
            "printf 'M\\000Value.swift\\000'",
            "printf ':100644 100644 %s %s M\\000' '\(fakeObjectA)' '\(fakeObjectB)'",
            "printf ':100644 100644 %s %s R100\\000Old.swift\\000' '\(fakeObjectA)' '\(fakeObjectB)'",
            "printf ':100644 100644 %s %s X\\000Value.swift\\000' '\(fakeObjectA)' '\(fakeObjectB)'",
            "printf ':100644 %s %s M\\000Value.swift\\000' '\(fakeObjectA)' '\(fakeObjectB)'"
        ]
        for (index, record) in records.enumerated() {
            let executable = try repository.executable(named: "raw-git-\(index)", script: fakeGit(raw: record))
            do {
                _ = try await GitCLIRevisionProvider(executableURL: executable).comparison(
                    repositoryURL: repository.url,
                    base: "HEAD^",
                    target: "HEAD"
                )
                XCTFail("Expected malformed raw output for \(record)")
            } catch let error as GitRevisionProviderError {
                XCTAssertEqual(error, .malformedNameStatus, record)
            }
        }
    }

    func testUnifiedDiffFailureIsReported() async throws {
        let repository = try TemporaryGitRepository()
        let executable = try repository.executable(named: "diff-git", script: fakeGit(
            catFile: "printf '%s blob 1\\nx\\n%s blob 1\\ny\\n' '\(fakeObjectA)' '\(fakeObjectB)'",
            other: "echo 'diff exploded' >&2; exit 2"
        ))

        do {
            _ = try await GitCLIRevisionProvider(executableURL: executable).comparison(
                repositoryURL: repository.url,
                base: "HEAD^",
                target: "HEAD"
            )
            XCTFail("Expected the unified diff to fail")
        } catch let GitRevisionProviderError.gitFailed(arguments, status, message) {
            XCTAssertEqual(arguments.first, "diff")
            XCTAssertTrue(arguments.contains("-U0"))
            XCTAssertEqual(status, 2)
            XCTAssertEqual(message, "diff exploded")
        }
    }

    func testWorkingTreeFilesHonorTheBlobLimitAndUTF8() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// base\n", to: "Value.swift")
        try repository.commit("base")
        try repository.write(String(repeating: "x", count: 64), to: "Large.swift")
        let spec = try RevisionSpec(base: .commit("HEAD"), target: .workingTree)

        do {
            _ = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: spec,
                limits: AnalysisLimits(maximumBlobBytes: 16)
            )
            XCTFail("Expected the blob limit")
        } catch let error as GitRevisionProviderError {
            XCTAssertEqual(error, .blobLimitExceeded(path: "Large.swift", limit: 16, actual: 64))
        }

        try repository.remove("Large.swift")
        try repository.write(Data([0xFF, 0xFE]), to: "Binary.swift")
        do {
            _ = try await GitCLIRevisionProvider().comparison(repositoryURL: repository.url, spec: spec)
            XCTFail("Expected invalid UTF-8")
        } catch let error as GitRevisionProviderError {
            XCTAssertEqual(error, .invalidUTF8(context: "Binary.swift"))
        }

        try repository.remove("Binary.swift")
        let unchanged = try await GitCLIRevisionProvider().comparison(repositoryURL: repository.url, spec: spec)
        XCTAssertEqual(unchanged.files, [])
    }

    /// A shell script standing in for git: `rev-parse` prints a commit, `diff --raw` prints `raw`, `cat-file` runs
    /// `catFile` and anything else runs `other`.
    private func fakeGit(
        raw: String = "printf ':100644 100644 %s %s M\\000Value.swift\\000' '\(fakeObjectA)' '\(fakeObjectB)'",
        catFile: String = "cat > /dev/null",
        other: String = ":"
    ) -> String {
        """
        #!/bin/sh
        case " $* " in
        *" rev-parse "*) echo 0123456789abcdef0123456789abcdef01234567 ;;
        *" --raw "*) \(raw) ;;
        *" cat-file "*)
        \(catFile)
        ;;
        *) \(other) ;;
        esac
        """
    }
}
