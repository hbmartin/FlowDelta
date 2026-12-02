@preconcurrency import ArgumentParser

/// `flowdelta explain`, reserved for explaining one node, function or source line of an analysis. It is not yet
/// available.
struct ExplainCommand: UnavailableCommand {
    static let configuration = unavailable("explain")
}
