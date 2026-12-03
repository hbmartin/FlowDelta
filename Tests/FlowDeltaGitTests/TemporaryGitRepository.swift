import FlowDeltaCore
import Foundation
import XCTest

/// A Git repository in a temporary directory, removed when released.
final class TemporaryGitRepository: @unchecked Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaGitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git(["init", "-q"])
        try git(["config", "user.name", "FlowDelta Tests"])
        try git(["config", "user.email", "flowdelta@example.invalid"])
        try git(["config", "commit.gpgsign", "false"])
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ value: String, to path: String) throws {
        try write(Data(value.utf8), to: path)
    }

    func write(_ value: Data, to path: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try value.write(to: file, options: .atomic)
    }

    func move(_ path: String, to destination: String) throws {
        let target = url.appendingPathComponent(destination)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: url.appendingPathComponent(path), to: target)
    }

    func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: url.appendingPathComponent(path))
    }

    func commit(_ message: String) throws {
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", message])
    }

    /// Writes an executable shell script into the repository directory, for standing in for git.
    func executable(named name: String, script: String) throws -> URL {
        let executable = url.appendingPathComponent(name)
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable
    }

    /// Runs the system git in the repository and returns its standard output.
    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        try XCTUnwrap(String(bytes: gitData(arguments), encoding: .utf8))
    }

    /// Runs the system git in the repository and returns its standard output.
    func gitData(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", url.path] + arguments
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(bytes: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "?"
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw NSError(
                domain: "TemporaryGitRepository",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(message)"]
            )
        }
        return data
    }

    /// The full object ID that `revision` names.
    func objectID(_ revision: String) throws -> String {
        try git(["rev-parse", "--verify", revision]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Object IDs that fake git executables report.
let fakeObjectA = String(repeating: "a", count: 40)
let fakeObjectB = String(repeating: "b", count: 40)

/// A shell script standing in for git. `rev-parse --show-cdup` prints an empty line (the repository is the top
/// level), `--version` runs `version`, another `rev-parse` runs `revParse`, `diff --raw` runs `raw`, `cat-file` runs
/// `catFile`, `ls-files` runs `untracked`, `diff --no-index` runs `noIndex` and anything else runs `other`.
func fakeGitScript(
    revParse: String = "echo 0123456789abcdef0123456789abcdef01234567",
    raw: String = "printf ':100644 100644 %s %s M\\000Value.swift\\000' '\(fakeObjectA)' '\(fakeObjectB)'",
    catFile: String = "cat > /dev/null",
    untracked: String = ":",
    noIndex: String = ":",
    version: String = "echo 'git version 2.39.5'",
    other: String = ":"
) -> String {
    """
    #!/bin/sh
    case " $* " in
    *" --show-cdup "*) echo ;;
    *" --version "*) \(version) ;;
    *" rev-parse "*) \(revParse) ;;
    *" --raw "*) \(raw) ;;
    *" cat-file "*)
    \(catFile)
    ;;
    *" ls-files --unmerged "*) : ;;
    *" ls-files "*) \(untracked) ;;
    *" --no-index "*) \(noIndex) ;;
    *) \(other) ;;
    esac
    """
}

/// Asserts that no two files in a comparison share a path.
func assertPathsAreUnique(_ comparison: RevisionComparison, file: StaticString = #filePath, line: UInt = #line) {
    let paths = comparison.files.map(\.path)
    XCTAssertEqual(Set(paths).count, paths.count, "Repeated paths in \(paths)", file: file, line: line)
}

/// Polls until `condition` holds or `timeout` passes.
func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
}
