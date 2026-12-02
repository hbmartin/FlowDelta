import Foundation

/// What a finished subprocess printed and how it exited.
public struct ProcessResult: Sendable {
    public let status: Int32
    public let standardOutput: Data
    public let standardError: Data

    public var standardOutputText: String {
        String(bytes: standardOutput, encoding: .utf8) ?? ""
    }

    public var standardErrorText: String {
        String(bytes: standardError, encoding: .utf8) ?? ""
    }
}

/// Runs trusted system tools, such as `tar` and `git`, with explicit arguments and no shell.
public enum ProcessRunner {
    /// Runs `executable` to completion. Output goes to temporary files rather than pipes, so a tool that prints a lot
    /// cannot block on a full pipe.
    public static func run(
        _ executable: URL,
        _ arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> ProcessResult {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowdelta-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let outputURL = scratch.appendingPathComponent("stdout")
        let errorURL = scratch.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: outputURL)
        let error = try FileHandle(forWritingTo: errorURL)
        defer {
            try? output.close()
            try? error.close()
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = error
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }
        if let environment {
            process.environment = environment
        }
        try process.run()
        process.waitUntilExit()
        return try ProcessResult(
            status: process.terminationStatus,
            standardOutput: Data(contentsOf: outputURL),
            standardError: Data(contentsOf: errorURL)
        )
    }

    /// The first executable named `name` in an absolute `PATH` directory, then in `/usr/bin` and `/bin`.
    public static func locate(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for directory in path + ["/usr/bin", "/bin"] {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name)
            let isDirectory = (try? candidate.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?
                .isDirectory ?? true
            if !isDirectory, FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}
