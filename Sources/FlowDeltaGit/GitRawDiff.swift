import FlowDeltaCore
import Foundation

/// One changed path from `git diff --raw -z --no-abbrev`, or an untracked file.
struct GitRawChange: Equatable, Sendable {
    /// Where a change was found, which decides how its unified diff is made.
    enum Origin: Equatable, Sendable {
        /// Listed by `git diff --raw`, so `git diff` describes it.
        case diff
        /// An untracked file, compared with `/dev/null`.
        case untracked
        /// A file the base commit has and the index no longer tracks, still in the working tree. `git diff` reports
        /// it deleted, so its blob is compared with the file on disk directly.
        case untrackedOverDeletion
    }

    /// The mode Git records for a submodule commit.
    static let gitlinkMode = "160000"
    static let missingObjectID = String(repeating: "0", count: 40)

    let oldMode: String
    let newMode: String
    let oldObjectID: String
    let newObjectID: String
    let oldPath: String?
    let newPath: String?
    var origin = Origin.diff
    var isTypeChange = false
    /// For a file renamed into a directory of its old name, or out of one of its new name, the paths of the
    /// comparison's other changes under that directory, which its diff leaves out in place of the whole directory.
    var changedPathsBesideRename: [String] = []
    /// Whether the glob pathspec of one of this change's paths outside ASCII, as `GitPath.globPathspec(_:)` makes it,
    /// also selects another path the comparison changes, so that a diff by its pathspecs could pair a file otherwise
    /// than the comparison did.
    var sharesGlobPathspec = false

    /// Whether either side is a submodule commit rather than a file.
    var isGitlink: Bool {
        oldMode == Self.gitlinkMode || newMode == Self.gitlinkMode
    }

    /// The old path when its language is supported.
    var supportedOld: (path: String, language: SourceLanguage)? {
        supported(path: oldPath, mode: oldMode)
    }

    /// The new path when its language is supported.
    var supportedNew: (path: String, language: SourceLanguage)? {
        supported(path: newPath, mode: newMode)
    }

    private func supported(path: String?, mode: String) -> (path: String, language: SourceLanguage)? {
        guard !isTypeChange || mode.hasPrefix("100"), let path, let language = SourceLanguage(path: path) else {
            return nil
        }
        return (path, language)
    }

    /// The distinct paths that select this change in `git diff`, by their bytes, sorted.
    var pathArguments: [String] {
        GitPath.distinctSorted([oldPath, newPath].compactMap(\.self))
    }

    /// The two paths of a renamed or copied file, or nil for any other change. Two names that differ only in their
    /// Unicode normalization are two paths, as they are to git.
    var renamedPaths: (old: String, new: String)? {
        guard let oldPath, let newPath, !GitPath.isSame(oldPath, as: newPath) else { return nil }
        return (oldPath, newPath)
    }

    /// The path that names this change in messages.
    var displayPath: String {
        newPath ?? oldPath ?? "file"
    }

    /// An untracked file, which has no old side.
    static func untracked(_ path: String) -> GitRawChange {
        GitRawChange(
            oldMode: "000000",
            newMode: "100644",
            oldObjectID: missingObjectID,
            newObjectID: missingObjectID,
            oldPath: nil,
            newPath: path,
            origin: .untracked
        )
    }
}

/// Reads the change list git prints for `diff --raw -z --no-abbrev`.
enum GitRawDiff {
    /// Options every `git diff` gets, so its output describes the raw blobs even when the repository configures an
    /// external diff driver or a textconv filter.
    static let rawContentOptions = ["--no-ext-diff", "--no-textconv"]

    /// The options that make `git diff` print the change list this type reads.
    static let options = ["--raw", "-z", "--no-abbrev"] + rawContentOptions
        + ["--find-renames", "--diff-filter=ACDMRTU"]

    /// Adds untracked files to a commit-to-working-tree change list.
    ///
    /// A path the commit has that the index no longer tracks, such as one left by `git rm --cached`, is listed as
    /// deleted, and the file on disk as untracked. The two become one change from the commit's blob to the file, so
    /// no path appears twice.
    static func adding(untracked paths: [String], to changes: [GitRawChange]) -> [GitRawChange] {
        var changes = changes
        var deletions: [String: Int] = [:]
        for (index, change) in changes.enumerated() {
            if change.newPath == nil, let path = change.oldPath {
                deletions[path] = index
            }
        }
        for path in paths {
            guard let index = deletions[path] else {
                changes.append(.untracked(path))
                continue
            }
            let deletion = changes[index]
            changes[index] = GitRawChange(
                oldMode: deletion.oldMode,
                newMode: "100644",
                oldObjectID: deletion.oldObjectID,
                newObjectID: GitRawChange.missingObjectID,
                oldPath: path,
                newPath: path,
                origin: .untrackedOverDeletion
            )
        }
        return changes
    }

    /// Gives each file renamed into a directory of its old name, or out of one of its new name, the other paths of
    /// `changes` under that directory, whatever their language, since git pairs any added file with any deleted one.
    /// Paths are matched and kept apart by their bytes, as git matches them.
    static func notingChangedPathsBesideRenames(in changes: [GitRawChange]) -> [GitRawChange] {
        notingChangedPathsBesideRenames(in: changes, listed: changes)
    }

    /// Gives each of `changes` renamed into a directory of its old name, or out of one of its new name, the other
    /// paths of `listed`, the changes `git diff --raw` listed, under that directory, whatever their language. They
    /// are found by binary search in a `GitListedPaths`, made only when such a rename needs it.
    static func notingChangedPathsBesideRenames(in changes: [GitRawChange], listed: [GitRawChange]) -> [GitRawChange] {
        let holding = changes.map { change in
            change.renamedPaths
                .flatMap { GitUnifiedDiffCommand.directoryHoldingRename(oldPath: $0.old, newPath: $0.new) }
        }
        guard holding.contains(where: { $0 != nil }) else { return changes }
        let paths = GitListedPaths(listed)
        return zip(changes, holding).map { change, directory in
            guard let directory, let renamed = change.renamedPaths else { return change }
            var change = change
            let own = [renamed.old, renamed.new].map { Array($0.utf8) }
            // The paths came from strings, so their bytes are UTF-8.
            change.changedPathsBesideRename = paths.paths(startingWith: directory).filter { !own.contains($0) }
                .compactMap { String(bytes: $0, encoding: .utf8) }
            return change
        }
    }

    /// Notes, for each of `changes`, whether the glob pathspec of one of its paths outside ASCII, with the exclusions
    /// of `GitPath.globDirectoryExclusions(_:)`, also selects another path of `listed`, the changes `git diff --raw`
    /// listed, whatever their language, since git pairs any added file with any deleted one: a path its wildcards
    /// select, as `GitPath.globSelects(_:_:)` says, a path that reads as its pattern does, or a path under a directory
    /// of that name that the change's diff does not leave out, since one of the change's own paths lies there too.
    /// Paths are compared by their bytes.
    ///
    /// Only the listed paths a glob could select are compared with the globs, as `GitGlobPathspec.paths(readBy:)`
    /// finds them by their byte counts first: those of as many bytes as a glob or its pattern, and those under a
    /// directory of that name where a change's own path lies. Up to `directGlobs` globs, `maximumDirectGlobs` unless
    /// a test says otherwise, are compared with each of those paths in one pass, without copying and sorting them
    /// into an index. More are compared through a `GitListedPaths` of only those paths, which finds the paths each
    /// glob could select by binary search, and all of them together take at most `maximumGlobSteps` steps. A change
    /// whose globs are not compared within them is noted as sharing one, so that it is diffed with the whole
    /// comparison, as git paired it.
    static func notingSharedGlobPathspecs(
        in changes: [GitRawChange],
        listed: [GitRawChange],
        directGlobs: Int = maximumDirectGlobs
    ) -> [GitRawChange] {
        let globs = changes.map(GitGlobPathspec.globs(of:))
        let count = globs.reduce(0) { $0 + $1.count }
        guard count > 0 else { return changes }
        let shares: [Bool]
        if count <= directGlobs {
            shares = GitGlobPathspec.selectAnother(globs, amongPathsOf: listed)
        } else {
            let paths = GitListedPaths(listed, including: GitGlobPathspec.paths(readBy: Array(globs.joined())))
            var budget = maximumGlobSteps
            shares = globs.map { globs in globs.contains { $0.selectsAnother(in: paths, budget: &budget) } }
        }
        return zip(changes, shares).map { change, shares in
            var change = change
            change.sharesGlobPathspec = shares
            return change
        }
    }

    /// The most globs `notingSharedGlobPathspecs(in:listed:directGlobs:)` compares with the paths they could select
    /// directly, each with each, rather than through an index of those paths. Comparing a glob with a path takes
    /// about a twentieth of the time copying and sorting the path does, so up to this many compare sooner directly.
    static let maximumDirectGlobs = 16

    /// The most steps `notingSharedGlobPathspecs(in:listed:directGlobs:)` takes to compare the globs of a
    /// comparison's changes with its paths through a `GitListedPaths`, as
    /// `GitListedPaths.globSelectsAnother(_:besides:budget:)` counts them.
    static let maximumGlobSteps = 1 << 22

    /// Parses records of the form `:<old mode> <new mode> <old object> <new object> <status>`, each followed by its
    /// path, or by the old and new paths for a rename or copy.
    static func parse(_ data: Data) throws -> [GitRawChange] {
        let fields = data.split(separator: 0, omittingEmptySubsequences: true)
        var index = 0
        var changes: [GitRawChange] = []
        while index < fields.count {
            let header = try decode(fields[index]).split(separator: " ", omittingEmptySubsequences: false)
            guard header.count == 5, header[0].first == ":", let status = header[4].first else {
                throw GitRevisionProviderError.malformedNameStatus
            }
            let pathCount = status == "R" || status == "C" ? 2 : 1
            guard index + pathCount < fields.count else { throw GitRevisionProviderError.malformedNameStatus }
            let first = try decode(fields[index + 1])
            let second = pathCount == 2 ? try decode(fields[index + 2]) : first
            let (oldPath, newPath): (String?, String?) = switch status {
            case "A": (nil, first)
            case "D": (first, nil)
            case "M", "R", "C", "T": (first, second)
            case "U": throw UnmergedIndexError(paths: [first])
            default: throw GitRevisionProviderError.malformedNameStatus
            }
            changes.append(GitRawChange(
                oldMode: String(header[0].dropFirst()),
                newMode: String(header[1]),
                oldObjectID: String(header[2]),
                newObjectID: String(header[3]),
                oldPath: oldPath,
                newPath: newPath,
                isTypeChange: status == "T"
            ))
            index += 1 + pathCount
        }
        return changes
    }

    /// Parses the NUL-separated paths `git ls-files -z` prints.
    static func parsePaths(_ data: Data) throws -> [String] {
        try data.split(separator: 0, omittingEmptySubsequences: true).map(decode)
    }

    /// Each unmerged index record has mode, object and stage before the first tab, then a literal path.
    static func unmergedPaths(_ data: Data) throws -> [String] {
        let paths = try parsePaths(data).map { entry in
            guard let tab = entry.firstIndex(of: "\t") else { throw GitRevisionProviderError.malformedNameStatus }
            return String(entry[entry.index(after: tab)...])
        }
        return Set(paths).sorted()
    }

    private static func decode(_ field: Data) throws -> String {
        guard let value = String(data: field, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: "name status")
        }
        return value
    }
}

struct UnmergedIndexError: Error, Sendable, CustomStringConvertible {
    let paths: [String]

    var description: String {
        let names = paths.map { String(reflecting: $0) }.joined(separator: ", ")
        return "Resolve unmerged index entries before comparing the index or working tree: \(names)."
    }
}
