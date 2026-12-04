@preconcurrency import ArgumentParser
import FlowDeltaAnalysis
import Foundation

/// Runs `flowdelta` with a ``CommandContext`` and maps its outcome to an exit status:
///
/// | Status | Meaning |
/// | --- | --- |
/// | 0 | Success, help, the version, or a reader that closed standard output early |
/// | 1 | An error while loading, analyzing or writing |
/// | 2 | A `--fail-on` gate that tripped, or `conflicts --exit-code` with findings |
/// | 64 | A usage error |
package struct CommandRunner: Sendable {
    package let context: CommandContext

    package init(context: CommandContext) {
        self.context = context
    }

    /// Parses `arguments`, which leave out the executable's name, runs the command they select, and returns the
    /// process exit status. Help and the version go to standard output; errors go to standard error. `SIGPIPE` is
    /// ignored from the first run on.
    ///
    /// The command runs on a thread with a deep stack, `DeepStack.run`, and its asynchronous work on
    /// `DeepStackExecutor`: reading, analyzing, writing and encoding a report nested as deep as
    /// `AnalysisLimits.maximumSyntaxDepth` recurses far deeper than the 512 KB stacks of Swift concurrency's threads
    /// on Darwin, or the 128 KB that musl gives a new thread, allow.
    package func run(_ arguments: [String], startDeepThread: DeepStack.ThreadStarter = DeepStack.startThread) -> Int32 {
        BrokenPipeSignal.ignore()
        let command: any ParsableCommand
        do {
            command = try FlowDeltaCommand.parseAsRoot(arguments)
        } catch {
            return finish(with: error)
        }
        let parsed = ParsedCommand(command)
        do {
            return try DeepStack.run({ [self] in execute(parsed.command) }, startThread: startDeepThread)
        } catch {
            return finish(with: error)
        }
    }

    /// Runs a parsed command and returns its exit status.
    private func execute(_ command: any ParsableCommand) -> Int32 {
        do {
            if let command = command as? any ContextualCommand {
                try command.run(context: context)
            } else {
                var command = command
                try command.run()
            }
            return EXIT_SUCCESS
        } catch let error as ValidationError {
            return finishUsage(error.description, of: type(of: command))
        } catch {
            return finish(with: error)
        }
    }

    /// Reports a usage error a command found while running, such as two outputs naming one file.
    private func finishUsage(_ message: String, of command: any ParsableCommand.Type) -> Int32 {
        let name = command.configuration.commandName.map { "flowdelta \($0)" } ?? "flowdelta"
        write("Error: \(message)\n  See '\(name) --help' for more information.\n", to: context.standardError)
        return ExitCode.validationFailure.rawValue
    }

    /// Writes the message for `error` and returns its exit status.
    private func finish(with error: any Error) -> Int32 {
        if error as? OutputWriterError == .brokenPipe {
            return EXIT_SUCCESS
        }
        let status = FlowDeltaCommand.exitCode(for: error).rawValue
        let message = FlowDeltaCommand.fullMessage(for: error)
        if !message.isEmpty {
            write(message + "\n", to: status == EXIT_SUCCESS ? context.standardOutput : context.standardError)
        }
        return status
    }

    /// Writes a message. It is all that is left to write, so a stream that cannot take it changes nothing.
    private func write(_ message: String, to stream: CommandOutputStream) {
        try? stream.write(message)
    }

    /// Runs `operation` on a detached task that prefers `DeepStackExecutor` and blocks the calling thread until it
    /// finishes, returning its result or throwing its error. Commands run synchronously because ArgumentParser 0.4
    /// and 0.5 have no async commands.
    static func wait<Value: Sendable>(
        for operation: @escaping @Sendable () async throws -> Value
    ) throws -> Value {
        let result = BlockingResult<Value>()
        let executor = try DeepStackExecutor.readyShared()
        Task.detached(executorPreference: executor) {
            do {
                try await result.complete(.success(operation()))
            } catch {
                result.complete(.failure(error))
            }
        }
        return try result.wait()
    }
}

/// A parsed command, passed to the deep-stack thread that runs it while the parsing thread waits.
private struct ParsedCommand: @unchecked Sendable {
    let command: any ParsableCommand

    init(_ command: any ParsableCommand) {
        self.command = command
    }
}

/// A result one thread completes and another waits for.
private final class BlockingResult<Value>: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<Value, any Error>?

    func complete(_ result: Result<Value, any Error>) {
        condition.lock()
        self.result = result
        condition.broadcast()
        condition.unlock()
    }

    func wait() throws -> Value {
        condition.lock()
        while true {
            if let result {
                condition.unlock()
                return try result.get()
            }
            condition.wait()
        }
    }
}
