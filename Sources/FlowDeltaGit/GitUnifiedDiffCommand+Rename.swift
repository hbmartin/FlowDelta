import FlowDeltaCore

public extension GitUnifiedDiffCommand {
    /// The arguments that diff a file renamed from `oldPath` in `base` to `newPath` in `target`, with the options of
    /// every unified diff, or nil when either side is the working tree. Git exits with status 0, and with no output
    /// when the file's bytes and mode are the same on both sides.
    ///
    /// `arguments(base:target:path:oldPath:)` gives git only the file's two paths, which also name the files under a
    /// directory of either name, so git can pair the paths otherwise than the whole comparison did: when a file is
    /// renamed and a directory takes its old path, a file in that directory can look more like the old file, and the
    /// renamed file then reads as new. These arguments name the file on each side instead, `<commit>:<path>` in a
    /// commit and `:0:<path>` in the index, so git compares only those two and keeps the comparison's pairing. Git
    /// still reads the paths' `.gitattributes` rules as when it diffs the two paths: the old path's diff driver
    /// chooses the diff algorithm, and either path can mark the file binary. Each side's file keeps its mode, so a
    /// change of mode reads as `old mode` and `new mode` lines, before any hunk. The headers name `a/<oldPath>` and
    /// `b/<newPath>`, without the `similarity index`, `rename from` and `rename to` lines of a diff of the two paths.
    ///
    /// Git cannot name a file in the working tree this way, so diff a file renamed there with
    /// `arguments(base:target:path:oldPath:)`.
    ///
    /// - Throws: `RevisionSpecError.unsupportedComparison` for a pair `RevisionSpec` does not allow.
    static func renameArguments(base: Side, target: Side, oldPath: String, newPath: String) throws -> [String]? {
        try renameDiffArguments(base: base, target: target, oldPath: oldPath, newPath: newPath)
            .map { globalOptions + $0 }
    }

    /// `renameArguments(base:target:oldPath:newPath:)` without the global options.
    internal static func renameDiffArguments(
        base: Side,
        target: Side,
        oldPath: String,
        newPath: String
    ) throws -> [String]? {
        _ = try RevisionSpec(base: base.endpoint, target: target.endpoint)
        guard let old = base.objectName(path: oldPath), let new = target.objectName(path: newPath) else { return nil }
        return ["diff"] + options + [old, new, "--"]
    }
}

private extension GitUnifiedDiffCommand.Side {
    /// How git names the file at `path` on this side, `<commit>:<path>` or `:0:<path>` for the index's own entry, or
    /// nil in the working tree, whose files are not objects. A stage is given for the index so that a path such as
    /// `1:x.swift` is not read as one.
    func objectName(path: String) -> String? {
        switch self {
        case let .commit(objectID): "\(objectID):\(path)"
        case .index: ":0:\(path)"
        case .workingTree: nil
        }
    }
}
