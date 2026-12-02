@preconcurrency import ArgumentParser

/// A subcommand whose name is reserved but whose feature is not available yet. It is hidden from help, and running
/// it is a usage error.
protocol UnavailableCommand: ContextualCommand {}

extension UnavailableCommand {
    func run(context: CommandContext) throws {
        try? context.standardError.write(unavailableCommandMessage(Self.configuration.commandName ?? ""))
        throw ExitCode.validationFailure
    }

    /// The configuration of a hidden, unavailable subcommand.
    static func unavailable(_ name: String) -> CommandConfiguration {
        CommandConfiguration(commandName: name, abstract: "Not yet available.", shouldDisplay: false)
    }
}

/// The error for running the unavailable subcommand `name`. Before the subcommand existed, `flowdelta <name> …`
/// analyzed a revision called `name`, so it says how to do that now.
func unavailableCommandMessage(_ name: String) -> String {
    "flowdelta \(name) is not yet available. To analyze a revision named `\(name)`, "
        + "run `flowdelta analyze \(name) …`.\n"
}
