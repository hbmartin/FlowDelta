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
    /// The paths are only ever pathspecs, never revisions, so a name such as `New..swift` cannot read as a range.
    /// Leaving a directory out takes pathspec magic, so the list starts with the global option
    /// `--no-literal-pathspecs` instead of `--literal-pathspecs`, and each pathspec is literal through its own magic:
    /// `:(literal)<path>` for each file and `:(exclude,literal)<path>/` for each directory. Git reads them so whatever
    /// `GIT_LITERAL_PATHSPECS`, `GIT_GLOB_PATHSPECS` and `GIT_NOGLOB_PATHSPECS` hold, but `GIT_ICASE_PATHSPECS` makes
    /// them ignore case, so leave it out of git's environment.
    ///
    /// - Throws: `RevisionSpecError.unsupportedComparison` for a pair `RevisionSpec` does not allow.
    static func renameArguments(base: Side, target: Side, oldPath: String, newPath: String) throws -> [String] {
        let files = [oldPath, newPath].map { ":(literal)\($0)" }
        let directories = [oldPath, newPath].map { ":(exclude,literal)\($0)/" }
        return try ["--no-literal-pathspecs"] + diffArguments(base: base, target: target, paths: files + directories)
    }
}
