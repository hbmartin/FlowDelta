import Foundation

/// Clones the repositories a dataset's cases come from.
public protocol RepositoryCloner: Sendable {
    /// Clones `url` without a working tree into `destination`, which does not exist yet.
    func clone(_ url: URL, into destination: URL) throws
}

/// Clones with git as a bare repository: nothing from the remote is checked out, and no hook runs.
///
/// The user's and the system's git configuration are ignored, so no credential, name or proxy setting reaches the
/// remote, and only https is allowed.
public struct GitRepositoryCloner: RepositoryCloner {
    public init() {}

    public func clone(_ url: URL, into destination: URL) throws {
        guard url.scheme == "https" else {
            throw FetchError.downloadFailed(url: url.absoluteString, reason: "not an https URL")
        }
        guard let git = ProcessRunner.locate("git") else {
            throw FetchError.toolNotFound("git")
        }
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        let result = try ProcessRunner.run(
            git,
            [
                "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never", "-c", "protocol.https.allow=always",
                "clone", "--bare", "--quiet", "--", url.absoluteString, destination.path
            ],
            environment: environment
        )
        guard result.status == 0 else {
            throw FetchError.toolFailed(tool: "git clone", status: result.status, message: result.standardErrorText)
        }
    }
}
