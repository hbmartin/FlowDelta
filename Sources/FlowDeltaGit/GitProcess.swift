import Dispatch
import FlowDeltaCore
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif
#if canImport(OSLog)
    import OSLog
#endif

/// Runs git commands in a repository with a fixed, prompt-free environment.
struct GitCommandRunner: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Git")
    let executableURL: URL
    let environment: [String: String]?
    /// The index git reads in place of the repository's, through `GIT_INDEX_FILE`, or nil for the repository's own.
    var indexFile: URL?

    /// Runs git and returns its output, requiring a zero exit status.
    func run(
        _ arguments: [String],
        in directory: URL,
        input: Data? = nil,
        consumer: PipeDrain.Consumer? = nil
    ) async throws -> Data {
        try await execute(arguments, in: directory, input: input, consumer: consumer).requireSuccess(arguments)
    }

    /// Runs git and returns its output, error output and exit status. Cancelling the calling task terminates git and
    /// throws `CancellationError`.
    ///
    /// - Parameters:
    ///   - directory: The directory git runs in, passed as `-C`.
    ///   - input: Written to git's standard input on its own thread while the output drains, so neither pipe can fill
    ///     and stall the other. Without input, git reads an empty standard input.
    ///   - consumer: Receives the output as it arrives instead of the returned data. When it throws, git is terminated
    ///     and the error is rethrown.
    func execute(
        _ arguments: [String],
        in directory: URL,
        input: Data? = nil,
        consumer: PipeDrain.Consumer? = nil
    ) async throws -> GitProcessResult {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-C", directory.path] + arguments
        process.environment = gitEnvironment
        let output = Pipe()
        let error = Pipe()
        let inputPipe = input.map { _ in Pipe() }
        process.standardOutput = output
        process.standardError = error
        if let inputPipe {
            process.standardInput = inputPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        let outputDrain = try PipeDrain(output.fileHandleForReading, consumer: consumer)
        defer { outputDrain.cancel() }
        let errorDrain = try PipeDrain(error.fileHandleForReading)
        defer { errorDrain.cancel() }
        let exit = ProcessExit()
        process.terminationHandler = { exit.finish($0.terminationStatus) }
        try process.run()
        if let input, let inputPipe {
            StandardInputWriter.start(input, to: inputPipe.fileHandleForWriting)
        }
        let running = RunningGit(process)
        let (outputResult, errorResult, status) = await withTaskCancellationHandler {
            let outputResult = await outputDrain.result()
            if case .failure = outputResult {
                running.terminate()
            }
            return await (outputResult, errorDrain.result(), exit.status())
        } onCancel: {
            Self.logger.info(
                "Terminating git \(arguments.first ?? "", privacy: .public) because its revision comparison was cancelled"
            )
            running.terminate()
            outputDrain.cancel()
            errorDrain.cancel()
        }
        try Task.checkCancellation()
        return try GitProcessResult(output: outputResult.get(), errorOutput: errorResult.get(), status: status)
    }

    /// Runs git and decodes its output as UTF-8.
    func string(_ arguments: [String], in directory: URL, context: String) async throws -> String {
        try await Self.decode(run(arguments, in: directory), context: context)
    }

    static func decode(_ data: Data, context: String) throws -> String {
        guard let value = String(data: data, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: context)
        }
        return value
    }

    /// This process's environment, or the one given, with prompts, optional locks and localized messages off.
    /// Pathspecs are literal, so a path such as `[id].swift` names only itself, and `GIT_DIFF_OPTS` is left out, so
    /// it cannot override a unified diff's `-U0`. `GIT_INDEX_FILE` names `indexFile` when it is set.
    private var gitEnvironment: [String: String] {
        var environment = environment ?? ProcessInfo.processInfo.environment
        if let indexFile {
            environment["GIT_INDEX_FILE"] = indexFile.path
        }
        environment["LC_ALL"] = "C"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_DIFF_OPTS"] = nil
        // Git rejects literal pathspecs combined with any other global pathspec mode.
        for key in ["GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS"] {
            environment[key] = nil
        }
        environment["GIT_LITERAL_PATHSPECS"] = "1"
        return environment
    }
}

/// What a finished git process wrote and how it exited.
struct GitProcessResult: Sendable {
    let output: Data
    let errorOutput: Data
    let status: Int32

    /// The error output as a message.
    var errorMessage: String {
        String(data: errorOutput, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "unknown error"
    }

    /// Returns the output when git exited with one of `statuses`, and throws `gitFailed` otherwise.
    func requireSuccess(_ arguments: [String], statuses: Set<Int32> = [0]) throws -> Data {
        guard statuses.contains(status) else {
            throw GitRevisionProviderError.gitFailed(arguments: arguments, status: status, message: errorMessage)
        }
        return output
    }
}

// swift6-safety-justification: status and waiter are only touched while holding lock.
/// Delivers a process's exit status from its termination handler to one waiting task.
final class ProcessExit: @unchecked Sendable {
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiter: CheckedContinuation<Int32, Never>?

    func finish(_ status: Int32) {
        lock.lock()
        exitStatus = status
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(returning: status)
    }

    func status() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            let status = exitStatus
            if status == nil {
                waiter = continuation
            }
            lock.unlock()
            if let status {
                continuation.resume(returning: status)
            }
        }
    }
}

// swift6-safety-justification: the box is immutable, and Process.terminate(), isRunning and kill(2) may be used from
// any thread.
/// Hands the running git process to the cancellation handler, which can run on any thread.
final class RunningGit: @unchecked Sendable {
    /// How long git has to exit after SIGTERM before it is killed.
    static let terminationGracePeriod: DispatchTimeInterval = .seconds(2)

    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Git")
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    /// Sends SIGTERM, then SIGKILL if Git is still running after the grace period. Foundation reaps the process
    /// and reports its exit.
    func terminate() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        #if os(Linux)
            // Linux Foundation waits for a socket inherited by Git and its helpers. Only signal an isolated
            // Git process group so those helpers can release it without signalling our own process group.
            let target = getpgid(pid) == pid ? -pid : pid
        #else
            let target = pid
        #endif
        kill(target, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.terminationGracePeriod) { [self] in
            guard process.isRunning else { return }
            Self.logger.error("git \(pid, privacy: .public) ignored SIGTERM; sending SIGKILL")
            kill(target, SIGKILL)
        }
    }
}

/// Writes a child's standard input on a dedicated thread, then closes it.
enum StandardInputWriter {
    /// Starts writing. A child that exits early ends the write with `EPIPE` instead of a `SIGPIPE` that would stop
    /// this process.
    static func start(_ data: Data, to handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        #if canImport(Darwin)
            _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        #endif
        let thread = Thread {
            withBrokenPipeSignalBlocked {
                writeAll(data, to: descriptor)
            }
            try? handle.close()
        }
        thread.start()
    }

    /// Writes until every byte is written or the write fails, retrying writes that a signal interrupts. `EPIPE`
    /// means the child stopped reading, which its exit status and output report.
    private static func writeAll(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, base + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written == 0 || errno != EINTR {
                    return
                }
            }
        }
    }

    /// Darwin suppresses `SIGPIPE` per descriptor. Elsewhere the writing thread blocks it, then discards any that
    /// arrived before unblocking, so the signal never reaches the process.
    private static func withBrokenPipeSignalBlocked(_ body: () -> Void) {
        #if canImport(Darwin)
            body()
        #else
            var signals = sigset_t()
            sigemptyset(&signals)
            sigaddset(&signals, SIGPIPE)
            var previous = sigset_t()
            pthread_sigmask(SIG_BLOCK, &signals, &previous)
            body()
            var timeout = timespec(tv_sec: 0, tv_nsec: 0)
            while sigtimedwait(&signals, nil, &timeout) == SIGPIPE {}
            pthread_sigmask(SIG_SETMASK, &previous, nil)
        #endif
    }
}
