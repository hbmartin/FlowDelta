@preconcurrency import ArgumentParser

/// `flowdelta paths`, reserved for listing the execution paths a change adds or removes. It is not yet available.
struct PathsCommand: UnavailableCommand {
    static let configuration = unavailable("paths")
}
