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
///   `GIT_GLOB_PATHSPECS` or `GIT_ICASE_PATHSPECS`. A renamed file's list, from `renameArguments`, starts with
///   `--no-literal-pathspecs` instead, and each of its pathspecs is literal through its own magic.
/// - Git lets `GIT_DIFF_OPTS` override `-U0`, so leave that variable out of git's environment.
/// - Foundation on macOS passes each argument with its accents decomposed, so a path outside ASCII could name
///   another file, or none, whatever the repository's `core.precomposeUnicode`. Such a path is never named: the
///   arguments of a file that has one diff the whole comparison, with no pathspec, and `patch(in:path:oldPath:)`
///   keeps the file's own patch from their output, whose headers spell each path as it was committed. That holds on
///   every platform, so every platform gets the same diff. Only `untrackedArguments(path:)` and
///   `textArguments(path:)` name a path whatever it holds, since git cannot diff a file outside the index otherwise.
///   `GitCLIRevisionProvider`, which knows every path the comparison changes, names such a path instead by a glob
///   pathspec in ASCII, as `GitPath.globPathspec(_:)` makes it, when that glob selects no other changed path, and
///   keeps the file's patch from that diff's output the same way.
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
    static let globalOptions = ["--literal-pathspecs"]

    /// The `git diff` options of every unified diff: no context lines, not even between hunks when the repository
    /// configures `diff.interHunkContext`, no color, the `a/` and `b/` path prefixes whatever `diff.noprefix` or
    /// `diff.mnemonicPrefix` configure, no external diff driver and no textconv filter.
    public static let options = ["-U0", "--inter-hunk-context=0", "--no-color", "--src-prefix=a/", "--dst-prefix=b/"]
        + GitRawDiff.rawContentOptions

    /// The arguments that diff one file from `base` to `target`.
    ///
    /// The pairs are those `RevisionSpec` allows: a commit with a commit, the index or the working tree, as
    /// `git diff A B`, `git diff --cached A` and `git diff A` compare them, and the index with the working tree, as
    /// `git diff` does. Renames are found, so a renamed file is one diff when both of its paths are given. Git exits
    /// with status 0.
    ///
    /// A path also names the files under a directory of that name, so when a file and a directory trade places, git
    /// prints their patches too. `patch(in:path:oldPath:)` keeps the file's own. For the same reason git can pair a
    /// renamed file's paths otherwise than the whole comparison did, so `GitCLIRevisionProvider` diffs a renamed
    /// file with `renameArguments(base:target:oldPath:newPath:changedPaths:)` instead.
    ///
    /// When either path is outside ASCII, the arguments name neither, and diff the whole comparison: its output holds
    /// every changed file's patch, and `patch(in:path:oldPath:)` keeps the file's own. Keep it from the output's
    /// bytes, before decoding it, since another file's patch need not be UTF-8.
    ///
    /// - Parameters:
    ///   - path: The file's path: its path in `target`, or in `base` when `target` no longer has it.
    ///   - oldPath: The file's path in `base` when it differs from `path`, as for a renamed file.
    /// - Throws: `RevisionSpecError.unsupportedComparison` for any other pair.
    public static func arguments(base: Side, target: Side, path: String, oldPath: String? = nil) throws -> [String] {
        try globalOptions + diffArguments(base: base, target: target, paths: pathspecs([path, oldPath ?? path]) ?? [])
    }

    /// The arguments that diff an untracked file at `path` with `/dev/null`, through `git diff --no-index`.
    ///
    /// Git exits with status 1 when the files differ, and a file differs from `/dev/null` even when it is empty, so
    /// status 1 is success here. The diff starts with `diff --git ` and names the file as `new file`.
    ///
    /// The path is an argument whatever it holds. Outside ASCII, Foundation on macOS decomposes it, and the file
    /// systems there find the file by either form, so the patch is the file's, but its headers spell the path
    /// decomposed, or precomposed when the repository's `core.precomposeUnicode` is on.
    public static func untrackedArguments(path: String) -> [String] {
        globalOptions + untrackedDiffArguments(path: path)
    }

    /// The arguments that diff two texts of the file at `path` that git cannot compare by itself, through
    /// `git diff --no-index --no-prefix`.
    ///
    /// A host needs them when a commit's blob is compared with a file outside the index: after `git rm --cached`
    /// keeps a file on disk, `git diff <commit>` reports it deleted and lists the file on disk as untracked, and once
    /// the file is edited, `GitCLIRevisionProvider` compares the blob with the file directly. Write the old text to
    /// `textPaths(path:).old` and the new text to `textPaths(path:).new`, both relative to an empty directory, and
    /// run git there. Git exits with status 0 when the texts match, with no diff, and 1 when they differ, with a diff
    /// that starts with `diff --git ` and whose headers name `a/<path>` and `b/<path>`, as `git diff` would. Their
    /// paths are arguments, so on macOS a path outside ASCII reaches git decomposed, and the headers spell it so
    /// unless `core.precomposeUnicode` is on where git runs.
    public static func textArguments(path: String) -> [String] {
        globalOptions + textDiffArguments(path: path)
    }

    /// Where `textArguments(path:)` reads the two texts of the file at `path`, relative to the directory git runs
    /// in: `a/<path>` for the old text and `b/<path>` for the new.
    public static func textPaths(path: String) -> (old: String, new: String) {
        ("a/\(path)", "b/\(path)")
    }

    /// `textArguments(path:)` without the global options.
    static func textDiffArguments(path: String) -> [String] {
        let paths = textPaths(path: path)
        return ["diff"] + options + ["--no-index", "--no-prefix", "--", paths.old, paths.new]
    }

    /// `arguments(base:target:path:oldPath:)` without the global options, for a runner whose environment already
    /// makes pathspecs literal, and with the file's pathspecs, or none for the whole comparison.
    static func diffArguments(base: Side, target: Side, paths: [String]) throws -> [String] {
        _ = try RevisionSpec(base: base.endpoint, target: target.endpoint)
        let cached: [String] = target == .index ? ["--cached"] : []
        let commits: [String] = [base, target].compactMap(\.objectID)
        return ["diff"] + options + ["--find-renames"] + cached + commits + ["--"] + paths
    }

    /// The distinct paths of `paths`, by their bytes and sorted, as a diff's literal pathspecs, or nil when one of
    /// them is outside ASCII, so that the diff must be the whole comparison's.
    static func pathspecs(_ paths: [String]) -> [String]? {
        paths.allSatisfy(GitPath.isASCII) ? GitPath.distinctSorted(paths) : nil
    }

    /// `untrackedArguments(path:)` without the global options.
    static func untrackedDiffArguments(path: String) -> [String] {
        ["diff"] + options + ["--no-index", "--", "/dev/null", path]
    }
}

extension GitUnifiedDiffCommand.Side {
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
