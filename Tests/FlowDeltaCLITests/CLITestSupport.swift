@testable import FlowDeltaCommandLine
import Foundation
import XCTest

/// Output a command wrote, captured in memory.
final class CapturedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    /// Everything written so far, or a placeholder for output that is not UTF-8.
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(bytes: data, encoding: .utf8) ?? "<not UTF-8: \(data.count) bytes>"
    }

    var stream: CommandOutputStream {
        CommandOutputStream { [self] chunk in
            lock.lock()
            data.append(chunk)
            lock.unlock()
        }
    }
}

/// Runs `flowdelta` in this process with captured standard output and standard error.
struct CommandHarness {
    let standardOutput = CapturedOutput()
    let standardError = CapturedOutput()
    var context: CommandContext

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: URL = FileManager.default.temporaryDirectory
    ) {
        context = CommandContext(
            environment: environment,
            currentDirectoryURL: directory,
            standardOutput: standardOutput.stream,
            standardError: standardError.stream
        )
    }

    func run(_ arguments: [String]) -> Int32 {
        CommandRunner(context: context).run(arguments)
    }
}

/// A Git repository in a directory, with git configured so the user's settings cannot change results.
struct GitFixture {
    let directory: URL
    let environment: [String: String]

    init(_ directory: URL, inheriting inherited: [String: String] = ProcessInfo.processInfo.environment) throws {
        self.directory = directory
        var environment = inherited.filter { $0.key == "PATH" || $0.key == "TMPDIR" }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        self.environment = environment
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try git("init", "-q", "--template=")
    }

    /// A fixture in a new temporary directory.
    static func temporary() throws -> GitFixture {
        try GitFixture(FileManager.default.temporaryDirectory.appending(
            path: "FlowDeltaCLITests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        ))
    }

    func write(_ text: String, to path: String) throws {
        let file = directory.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func commit(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-qm", message)
    }

    /// The full object ID that `revision` names.
    func objectID(_ revision: String) throws -> String {
        try git("rev-parse", "--verify", revision).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A harness whose git runs with this fixture's environment.
    func harness() -> CommandHarness {
        CommandHarness(environment: environment, directory: directory)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = directory
        process.environment = environment
        process.arguments = [
            "-c", "user.name=FlowDelta", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
            "-c", "core.hooksPath=/dev/null"
        ] + arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(bytes: data, encoding: .utf8) ?? "Git returned non-UTF-8 output"
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "GitFixture",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(message)"]
            )
        }
        return message
    }
}

extension XCTestCase {
    /// A new empty temporary directory, removed when the test ends.
    func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "FlowDeltaCLITests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// A Git fixture in a new temporary directory, removed when the test ends.
    func temporaryGitFixture() throws -> GitFixture {
        let fixture = try GitFixture.temporary()
        addTeardownBlock { fixture.remove() }
        return fixture
    }
}
