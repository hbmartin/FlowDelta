@preconcurrency import ArgumentParser

/// A subcommand whose name is reserved but whose feature is not available yet. It is hidden from help, and running
/// it is a usage error.
protocol UnavailableCommand: ContextualCommand {}

extension UnavailableCommand {
    func run(context: CommandContext) throws {
        let name = Self.configuration.commandName ?? "this command"
        try? context.standardError.write("flowdelta \(name) is not yet available.\n")
        throw ExitCode.validationFailure
    }

    /// The configuration of a hidden, unavailable subcommand.
    static func unavailable(_ name: String) -> CommandConfiguration {
        CommandConfiguration(commandName: name, abstract: "Not yet available.", shouldDisplay: false)
    }
}
