import FlowDeltaCore
import Foundation

extension GitCommandRunner {
    /// Resolves a commit-ish to its full object ID.
    ///
    /// `--end-of-options` keeps a revision that starts with `-`, such as a ref created with `git update-ref`, from
    /// being read as an option. `rev-parse` learned it in git 2.30, so when the lookup fails on an older git the
    /// failure says so.
    func resolveCommit(_ revision: String, in directory: URL, context: String) async throws -> String {
        let arguments = ["rev-parse", "--verify", "--end-of-options", "\(revision)^{commit}"]
        let result = try await execute(arguments, in: directory)
        if result.status != 0, let hint = await oldVersionHint(in: directory) {
            throw GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: hint + result.errorMessage
            )
        }
        return try Self.decode(result.requireSuccess(arguments), context: context)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves both commit-ishes, then finds their best common ancestor. Unrelated histories throw `noMergeBase`.
    func mergeBase(_ first: String, _ second: String, in directory: URL, context: String) async throws -> String {
        let firstID = try await resolveCommit(first, in: directory, context: context)
        let secondID = try await resolveCommit(second, in: directory, context: context)
        let arguments = ["merge-base", firstID, secondID]
        let result = try await execute(arguments, in: directory)
        // merge-base exits with status 1 and prints nothing when the commits share no history.
        if result.status == 1, result.output.isEmpty, result.errorOutput.isEmpty {
            throw GitRevisionProviderError.noMergeBase(first: first, second: second)
        }
        return try Self.decode(result.requireSuccess(arguments), context: context)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Finds the top level of the repository that contains `directory`, which every path git prints is relative to.
    ///
    /// `rev-parse --show-cdup` prints the way up from inside a work tree, the work tree's absolute path from a git
    /// directory outside it, such as one with `core.worktree` set, and nothing when there is no work tree, as in a
    /// bare repository, where `directory` serves as the top level. Unlike `--show-toplevel` it does not fail without
    /// a work tree. The way up is not standardized, so `..` leaves a symbolic link the way git did.
    func topLevel(of directory: URL) async throws -> URL {
        var path = try await string(["rev-parse", "--show-cdup"], in: directory, context: "repository top level")
        if path.hasSuffix("\n") {
            path.removeLast()
        }
        if path.isEmpty {
            return directory
        }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return directory.appendingPathComponent(path, isDirectory: true)
    }

    /// Whether `cat-file --batch-check` reads requests that end with a NUL, and ends its answers with one, under `-Z`,
    /// which git 2.43 added. A git whose version cannot be read is taken not to.
    func batchReadsNULTerminatedRequests(in directory: URL) async -> Bool {
        guard let version = await version(in: directory) else { return false }
        return (version.major, version.minor) >= (2, 43)
    }

    /// Returns a message naming the git version when it is older than 2.30, and `nil` otherwise.
    private func oldVersionHint(in directory: URL) async -> String? {
        guard let version = await version(in: directory), (version.major, version.minor) < (2, 30) else { return nil }
        return "FlowDelta needs git 2.30 or later, which understands --end-of-options; found git version \(version.name). "
    }

    /// The version `git --version` prints, as `name`, such as `2.43.0`, and its first two numbers, or nil when it
    /// prints no version.
    private func version(in directory: URL) async -> (name: String, major: Int, minor: Int)? {
        guard let output = try? await string(["--version"], in: directory, context: "git version") else {
            return nil
        }
        let words = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard words.count >= 3, words[0] == "git", words[1] == "version" else { return nil }
        let numbers = words[2].split(separator: ".").prefix(2).compactMap { Int($0) }
        guard numbers.count == 2 else { return nil }
        return (String(words[2]), numbers[0], numbers[1])
    }
}
