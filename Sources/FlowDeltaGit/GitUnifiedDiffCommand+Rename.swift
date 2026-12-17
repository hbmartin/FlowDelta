import FlowDeltaCore

public extension GitUnifiedDiffCommand {
    /// The arguments that diff a file renamed from `oldPath` in `base` to `newPath` in `target`, with the options of
    /// every unified diff. Git exits with status 0, and prints the rename's headers without a hunk when the file's
    /// bytes and mode are the same on both sides.
    ///
    /// `arguments(base:target:path:oldPath:)` gives git the file's two paths, which also name the files under a
    /// directory of either name, so git can pair the paths otherwise than the whole comparison did: when a file is
    /// renamed and a directory takes its old path, a file in that directory can look more like the old file, and the
    /// renamed file then reads as new. These arguments give git the two paths and leave out every file under a
    /// directory of either name, so git sees only the two files and pairs them as the comparison did, on any pair of
    /// sides. Git reads the paths' `.gitattributes` rules as in any diff of them: the old path's diff driver chooses
    /// the diff algorithm, and either path can mark the file binary. Before any hunk, a change of mode reads as
    /// `old mode` and `new mode` lines, and the rename as `similarity index`, `rename from` and `rename to` lines.
    ///
    /// A file can also move into a directory of its own old name, as `Nest.swift` does to `Nest.swift/Moved.swift`,
    /// or out of one of its new name. Leaving out that directory would leave out the file's other path too, and the
    /// file would read as deleted or new, so the arguments leave out instead each of `changedPaths` under it, by its
    /// own path. Only files added or deleted there can take the place of either path, so `changedPaths` need only
    /// hold the comparison's changes, as `git diff --raw` lists them, and holding them all is as good. Without them,
    /// git can pair either path with another file it sees changed in that directory.
    ///
    /// The paths are only ever pathspecs, never revisions, so a name such as `New..swift` cannot read as a range.
    /// Leaving a directory out takes pathspec magic, so the list starts with the global option
    /// `--no-literal-pathspecs` instead of `--literal-pathspecs`, and each pathspec is literal through its own magic:
    /// `:(literal)<path>` for each file and `:(exclude,literal)<path>/` for each directory. Git reads them so whatever
    /// `GIT_LITERAL_PATHSPECS`, `GIT_GLOB_PATHSPECS` and `GIT_NOGLOB_PATHSPECS` hold, but `GIT_ICASE_PATHSPECS` makes
    /// them ignore case, so leave it out of git's environment.
    ///
    /// - Parameter changedPaths: The old and new paths of the comparison's changes, which the arguments leave out
    ///   where they lie under a directory of one of the file's names that holds the other. Order and repeats do not
    ///   matter, and the file's own paths are never left out.
    /// - Throws: `RevisionSpecError.unsupportedComparison` for a pair `RevisionSpec` does not allow.
    static func renameArguments(
        base: Side,
        target: Side,
        oldPath: String,
        newPath: String,
        changedPaths: [String]
    ) throws -> [String] {
        let paths = [oldPath, newPath]
        let holding = directoryHoldingRename(oldPath: oldPath, newPath: newPath)
        let files = paths.map { ":(literal)\($0)" }
        let exclusions = paths.flatMap { path in
            let directory = path + "/"
            guard directory == holding else { return [":(exclude,literal)\(directory)"] }
            // A changed path that holds one of the file's paths as a directory would leave that path out too.
            let others = changedPaths.filter { changed in
                changed.hasPrefix(directory) && !paths.contains { $0 == changed || $0.hasPrefix(changed + "/") }
            }
            return Set(others).sorted().map { ":(exclude,literal)\($0)" }
        }
        return try ["--no-literal-pathspecs"] + diffArguments(base: base, target: target, paths: files + exclusions)
    }

    /// `renameArguments(base:target:oldPath:newPath:changedPaths:)` without changed paths, for a host that knows none.
    /// Git can then pair either path with another file it sees changed in a directory of one name that holds the
    /// other.
    ///
    /// - Throws: `RevisionSpecError.unsupportedComparison` for a pair `RevisionSpec` does not allow.
    static func renameArguments(base: Side, target: Side, oldPath: String, newPath: String) throws -> [String] {
        try renameArguments(base: base, target: target, oldPath: oldPath, newPath: newPath, changedPaths: [])
    }
}

extension GitUnifiedDiffCommand {
    /// The directory, with its trailing `/`, that one of a renamed file's paths names and that holds the other, or
    /// nil when neither path lies under the other.
    static func directoryHoldingRename(oldPath: String, newPath: String) -> String? {
        if newPath.hasPrefix(oldPath + "/") {
            return oldPath + "/"
        }
        return oldPath.hasPrefix(newPath + "/") ? newPath + "/" : nil
    }
}
