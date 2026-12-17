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
    /// Each path left out so takes an argument, and Foundation on macOS will not start a process with more than
    /// 4,096. Past `maximumExcludedPaths` of them, or `maximumExcludedPathBytes`, the arguments diff the whole
    /// comparison instead, with the same sides and options and no pathspec, so git finds the renames among all of its
    /// changes and pairs the file as `git diff --raw` did. A directory's changes alone could pair otherwise. Its
    /// output holds every changed file's patch, and `patch(in:path:oldPath:)` keeps the file's own: keep it from the
    /// output's bytes, before decoding it, since another file's patch need not be UTF-8. So do they when one of the
    /// paths they would name is outside ASCII, which Foundation on macOS would pass git decomposed, as
    /// `arguments(base:target:path:oldPath:)` does.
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
        let pathspecs = [oldPath, newPath].allSatisfy(GitPath.isASCII)
            ? renamePathspecs(oldPath: oldPath, newPath: newPath, changedPaths: changedPaths) : nil
        return try ["--no-literal-pathspecs"] + diffArguments(base: base, target: target, paths: pathspecs ?? [])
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
    /// The pathspecs of `renameArguments(base:target:oldPath:newPath:changedPaths:)`, or nil when the arguments
    /// diff the whole comparison instead.
    ///
    /// `GitComparisonPlan` also diffs a file with a path outside ASCII this way, and names that path by its glob
    /// pathspec, as `GitPath.globPathspec(_:)` makes it, in place of `:(literal)`: a glob with a wildcard selects no
    /// file under a directory of its path's name, so only a path in ASCII needs the files under its directory left
    /// out. A glob does select the files under a directory named as its pattern reads, which
    /// `GitPath.globDirectoryExclusions(_:)` leaves out, unless the file's other path lies there. The plan uses them
    /// only where no other changed path matches either glob, and `renameArguments` never does.
    static func renamePathspecs(oldPath: String, newPath: String, changedPaths: [String]) -> [String]? {
        let paths = [oldPath, newPath]
        // Only a literal pathspec selects the files under a directory of its path's name.
        let holding = directoryHoldingRename(oldPath: oldPath, newPath: newPath).flatMap { directory in
            paths.contains { GitPath.isASCII($0) && GitPath.isSame($0 + "/", as: directory) } ? directory : nil
        }
        // A changed path that holds one of the file's paths as a directory would leave that path out too.
        let others = holding.map { directory in
            GitPath.distinctSorted(changedPaths.filter { changed in
                GitPath.hasPrefix(changed, directory) && !paths.contains { path in
                    GitPath.isSame(path, as: changed) || GitPath.hasPrefix(path, changed + "/")
                }
            })
        } ?? []
        guard others.count <= maximumExcludedPaths,
              others.reduce(0, { $0 + $1.utf8.count }) <= maximumExcludedPathBytes,
              others.allSatisfy(GitPath.isASCII)
        else {
            return nil
        }
        let files = paths.map { GitPath.isASCII($0) ? ":(literal)\($0)" : GitPath.globPathspec($0) }
        let exclusions = paths.filter(GitPath.isASCII).flatMap { path in
            let directory = path + "/"
            guard let holding, GitPath.isSame(directory, as: holding) else {
                return [":(exclude,literal)\(directory)"]
            }
            return others.map { ":(exclude,literal)\($0)" }
        }
        return files + exclusions + GitPath.globDirectoryExclusions(paths)
    }

    /// The most changed paths `renameArguments(base:target:oldPath:newPath:changedPaths:)` leaves out one by one,
    /// well under the 4,096 arguments Foundation on macOS allows a process.
    static let maximumExcludedPaths = 256
    /// The most bytes of changed paths `renameArguments(base:target:oldPath:newPath:changedPaths:)` leaves out one
    /// by one, well under the bytes of arguments and environment any system allows a process.
    static let maximumExcludedPathBytes = 64 * 1024

    /// The directory, with its trailing `/`, that one of a renamed file's paths names and that holds the other, or
    /// nil when neither path lies under the other. The paths are compared by their bytes, as git compares them.
    static func directoryHoldingRename(oldPath: String, newPath: String) -> String? {
        if GitPath.hasPrefix(newPath, oldPath + "/") {
            return oldPath + "/"
        }
        return GitPath.hasPrefix(oldPath, newPath + "/") ? newPath + "/" : nil
    }
}
