import ArgumentParser
import FlowDeltaBenchKit

/// The `flowdelta-bench` root command.
public struct BenchCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "flowdelta-bench",
        abstract: "Measure FlowDelta's accuracy and speed on public datasets."
    )

    public init() {}
}
