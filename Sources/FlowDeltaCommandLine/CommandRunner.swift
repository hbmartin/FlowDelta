@preconcurrency import ArgumentParser
import Foundation

/// Runs `flowdelta` with a ``CommandContext`` and maps its outcome to an exit status:
///
/// | Status | Meaning |
/// | --- | --- |
/// | 0 | Success, help, the version, or a reader that closed standard output early |
/// | 1 | An error while loading, analyzing or writing |
/// | 2 | Reserved for a `--fail-on` gate |
/// | 64 | A usage error, including a subcommand that is not yet available |
package struct CommandRunner: Sendable {
    package let context: CommandContext

    package init(context: CommandContext) {
        self.context = context
    }

    /// Parses `arguments`, which leave out the executable's name, runs the command they select, and returns the
    /// process exit status. Help and the version go to standard output; errors go to standard error.
    package func run(_ arguments: [String]) -> Int32 {
        do {
            var command = try FlowDeltaCommand.parseAsRoot(arguments)
            if let command = command as? any ContextualCommand {
                try command.run(context: context)
            } else {
                try command.run()
            }
            return EXIT_SUCCESS
        } catch {
            return finish(with: error)
        }
    }

    /// Writes the message for `error` and returns its exit status.
    private func finish(with error: any Error) -> Int32 {
        if error as? OutputWriterError == .brokenPipe {
            return EXIT_SUCCESS
        }
        let status = FlowDeltaCommand.exitCode(for: error).rawValue
        let message = FlowDeltaCommand.fullMessage(for: error)
        guard !message.isEmpty else { return status }
        do {
            try (status == EXIT_SUCCESS ? context.standardOutput : context.standardError).write(message + "\n")
        } catch {
            // The message is all that is left to write, so a stream that cannot take it changes nothing.
        }
        return status
    }

    /// Runs `operation` on a detached task and blocks the calling thread until it finishes, returning its result or
    /// throwing its error. Commands run synchronously because ArgumentParser 0.4 and 0.5 have no async commands.
    static func wait<Value: Sendable>(
        for operation: @escaping @Sendable () async throws -> Value
    ) throws -> Value {
        let result = BlockingResult<Value>()
        Task.detached {
            do {
                try await result.complete(.success(operation()))
            } catch {
                result.complete(.failure(error))
            }
        }
        return try result.wait()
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
