@preconcurrency import ArgumentParser
import FlowDeltaCore

/// The `flowdelta` command. It lives in a library so tests import it on every Xcode, and the executable only runs it
/// through ``CommandRunner``.
///
/// `analyze` is the default subcommand, so `flowdelta A B` analyzes `A` against `B`. A revision that shares a
/// subcommand's name is analyzed with `flowdelta analyze <revision>`.
public struct FlowDeltaCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "flowdelta",
        abstract: "Explain how two Git revisions change source control and data flow.",
        discussion: """
        Without a subcommand, flowdelta runs analyze. To analyze a revision named like a subcommand, \
        run flowdelta analyze <revision>.
        """,
        version: FlowDeltaVersion.current,
        subcommands: [
            AnalyzeCommand.self,
            ExplainCommand.self,
            InterdiffCommand.self,
            PathsCommand.self,
            StackCommand.self,
            ConflictsCommand.self
        ],
        defaultSubcommand: AnalyzeCommand.self
    )

    public init() {}
}
