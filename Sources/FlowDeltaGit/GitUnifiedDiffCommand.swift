import FlowDeltaCore

/// The git arguments for one file's unified diff, as `FileComparison.unifiedDiff` describes it: no context lines, no
/// color, and the raw contents even when the repository configures an external diff driver or a textconv filter.
///
/// `GitCLIRevisionProvider` makes its diffs with these commands, so a host with its own revision provider that runs
/// them gets the same diffs. Run git in the repository's top level, with paths relative to it as `git diff --raw`
/// prints them, and pass the arguments as they are, after any `-C`:
///
/// - Every list starts with the global option `--literal-pathspecs`, so a path such as `[id].swift` names only
///   itself. It agrees with `GIT_LITERAL_PATHSPECS`, but git refuses it when the environment turns on
///   `GIT_GLOB_PATHSPECS` or `GIT_ICASE_PATHSPECS`.
/// - Git lets `GIT_DIFF_OPTS` override `-U0`, so leave that variable out of git's environment.
public enum GitUnifiedDiffCommand {
    /// One side of a comparison.
    public enum Side: Hashable, Sendable {
        /// A commit, by its full object ID.
        case commit(String)
        /// The staged contents of the index.
        case index
        /// The files on disk.
        case workingTree
    }

    /// The global option every argument list starts with, so that pathspecs are literal.
    private static let globalOptions = ["--literal-pathspecs"]

    /// The `git diff` options of every unified diff: no context lines, not even between hunks when the repository
    /// configures `diff.interHunkContext`, no color, no external diff driver and no textconv filter.
    public static let options = ["-U0", "--inter-hunk-context=0", "--no-color"] + GitRawDiff.rawContentOptions

    /// The arguments that diff one file from `base` to `target`.
    ///
    /// The pairs are those `RevisionSpec` allows: a commit with a commit, the index or the working tree, as
    /// `git diff A B`, `git diff --cached A` and `git diff A` compare them, and the index with the working tree, as
    /// `git diff` does. Renames are found, so a renamed file is one diff when both of its paths are given. Git exits
    /// with status 0.
    ///
    /// - Parameters:
    ///   - path: The file's path: its path in `target`, or in `base` when `target` no longer has it.
    ///   - oldPath: The file's path in `base` when it differs from `path`, as for a renamed file.
    /// - Throws: `RevisionSpecError.unsupportedComparison` for any other pair.
    public static func arguments(base: Side, target: Side, path: String, oldPath: String? = nil) throws -> [String] {
        try globalOptions + diffArguments(base: base, target: target, paths: Set([path, oldPath ?? path]).sorted())
    }

    /// The arguments that diff an untracked file at `path` with `/dev/null`, through `git diff --no-index`.
    ///
    /// Git exits with status 1 when the files differ, and a file differs from `/dev/null` even when it is empty, so
    /// status 1 is success here. The diff starts with `diff --git ` and names the file as `new file`.
    public static func untrackedArguments(path: String) -> [String] {
        globalOptions + untrackedDiffArguments(path: path)
    }

    /// `arguments(base:target:path:oldPath:)` without the global options, for a runner whose environment already
    /// makes pathspecs literal, and with the file's distinct paths, sorted.
    static func diffArguments(base: Side, target: Side, paths: [String]) throws -> [String] {
        _ = try RevisionSpec(base: base.endpoint, target: target.endpoint)
        let cached: [String] = target == .index ? ["--cached"] : []
        let commits: [String] = [base, target].compactMap(\.objectID)
        return ["diff"] + options + ["--find-renames"] + cached + commits + ["--"] + paths
    }

    /// `untrackedArguments(path:)` without the global options.
    static func untrackedDiffArguments(path: String) -> [String] {
        ["diff"] + options + ["--no-index", "--", "/dev/null", path]
    }
}

private extension GitUnifiedDiffCommand.Side {
    /// The endpoint `RevisionSpec` checks the side as.
    var endpoint: RevisionEndpoint {
        switch self {
        case let .commit(objectID): .commit(objectID)
        case .index: .index
        case .workingTree: .workingTree
        }
    }

    /// The commit `git diff` names on its command line; the index and working tree are implied by its options.
    var objectID: String? {
        guard case let .commit(objectID) = self else { return nil }
        return objectID
    }
}
