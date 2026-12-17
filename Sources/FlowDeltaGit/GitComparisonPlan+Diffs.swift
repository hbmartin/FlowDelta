import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// How one change's unified diff is made.
    enum DiffCommand: Equatable, Sendable {
        /// `git diff` with these arguments, whose output holds the change's patch.
        case paths([String])
        /// The whole comparison's diff, which `unifiedDiffs(for:runner:)` runs once for every change that needs it.
        case wholeComparison
        /// `git diff --no-index` of an untracked file with these arguments.
        case untracked([String])
        /// An empty placeholder, for a file the index no longer tracks, which `diffAgainstDisk` diffs later.
        case placeholder
    }

    /// Runs `git diff -U0` for each change from the top level, at most eight at a time, and returns the diffs in
    /// change order. `GitUnifiedDiffCommand` builds each command, without the global option `--literal-pathspecs`
    /// that the runner's environment already sets, and each diff keeps only the change's own patch, as
    /// `GitUnifiedDiffCommand.patch(in:path:oldPath:)` reads it, before it is decoded: a path also names the files
    /// under a directory of that name, so a file replaced by a directory, or a directory by a file, would otherwise
    /// carry their patches, which need not be UTF-8.
    ///
    /// A renamed file is diffed with `GitUnifiedDiffCommand.renameArguments`, which leaves out the files under a
    /// directory of either of its names, so its diff pairs the paths as the comparison did: given only the two paths,
    /// git can pair the old one with a file in a directory that took its place. Where one name's directory holds the
    /// other path, it leaves out instead the change list's other paths there, which `changes(runner:)` noted before
    /// it set aside the files of other languages. Its paths stay pathspecs, so git reads their attributes, which
    /// choose the diff algorithm and whether the file is binary, and compares the two sides' modes, so a renamed file
    /// made executable keeps that change. Its command keeps its own global option, `--no-literal-pathspecs`, which
    /// lets its pathspecs carry their magic.
    ///
    /// A path outside ASCII cannot reach git as an argument, so it is named by its glob pathspec, as
    /// `GitPath.globPathspec(_:)` makes it, in ASCII, which also selects any other path of as many bytes that agrees
    /// with it wherever it is ASCII, and a path that reads as its pattern does. Git could pair such a path with the
    /// file, so where one of the comparison's other changed paths matches, as `changes(runner:)` noted, the file is
    /// diffed with the whole comparison instead. So is a rename that would leave out more than a few hundred paths.
    /// The files under a directory named as the pattern reads are left out by `GitPath.globDirectoryExclusions(_:)`.
    /// A diff by glob pathspecs that still pairs the file's paths otherwise than the change does, as
    /// `GitPatchSection.pairs(_:path:oldPath:)` checks, or holds no patch of the file, is set aside, and the file
    /// diffed with the whole comparison too, by a run of that diff once the others have ended.
    ///
    /// The whole comparison's diff runs once, beside the others, however many files need it, and is read as it
    /// arrives, keeping only the patches that name their paths. Each keeps its own patch from their bytes, as
    /// `GitWholeDiff` finds it, so that another file's patch need not be UTF-8. That diff is one of the eight, so
    /// seven others run beside it.
    ///
    /// An untracked file is compared with `/dev/null` through `git diff --no-index`. A file the index no longer tracks
    /// gets an empty placeholder here, and `diffAgainstDisk` once its texts are read.
    func unifiedDiffs(for changes: [GitRawChange], runner: GitCommandRunner) async throws -> [String] {
        let commands = try changes.map(diffCommand)
        let wholePaths = zip(changes, commands).filter { $0.1 == .wholeComparison }
            .flatMap { change, _ in [change.oldPath, change.newPath].compactMap(\.self) }
        let needsWhole = !wholePaths.isEmpty
        async let whole = wholeDiff(keeping: wholePaths, runner: runner)
        let topLevel = topLevel
        // Nil for a change whose patch comes from the whole comparison's diff.
        let diffs: [String?] = try await Array(zip(changes, commands)).concurrentMap(
            maximumConcurrency: Self.maximumConcurrentDiffs - (needsWhole ? 1 : 0)
        ) { change, command in
            switch command {
            case let .paths(arguments):
                let output = try await runner.run(arguments, in: topLevel)
                guard change.pathArguments.allSatisfy(GitPath.isASCII)
                    || GitPatchSection.pairs(output, path: change.displayPath, oldPath: change.oldPath)
                else { return nil }
                return try GitCommandRunner.decode(
                    GitUnifiedDiffCommand.patch(in: output, path: change.displayPath, oldPath: change.oldPath),
                    context: "diff for \(change.displayPath)"
                )
            case let .untracked(arguments):
                return try await Self.noIndexDiff(
                    runner.execute(arguments, in: topLevel),
                    arguments: arguments,
                    path: change.displayPath
                )
            case .wholeComparison:
                return nil
            case .placeholder:
                return ""
            }
        }
        let planned = try await whole
        let unpaired = zip(changes, commands).enumerated().filter { index, pair in
            diffs[index] == nil && pair.1 != .wholeComparison
        }
        let retried = try await wholeDiff(
            keeping: unpaired.flatMap { _, pair in [pair.0.oldPath, pair.0.newPath].compactMap(\.self) },
            runner: runner
        )
        return try zip(changes, commands).enumerated().map { index, pair in
            let (change, command) = pair
            if let diff = diffs[index] {
                return diff
            }
            let whole = command == .wholeComparison ? planned : retried
            return try GitCommandRunner.decode(
                whole?.patch(path: change.displayPath, oldPath: change.oldPath) ?? Data(),
                context: "diff for \(change.displayPath)"
            )
        }
    }

    /// How `unifiedDiffs(for:runner:)` diffs `change`.
    func diffCommand(for change: GitRawChange) throws -> DiffCommand {
        let (baseSide, targetSide) = (base.diffSide, target.diffSide)
        switch change.origin {
        case .diff:
            guard let paths = change.renamedPaths else {
                if let pathspecs = GitUnifiedDiffCommand.pathspecs(change.pathArguments) {
                    return try .paths(GitUnifiedDiffCommand.diffArguments(
                        base: baseSide,
                        target: targetSide,
                        paths: pathspecs
                    ))
                }
                guard !change.sharesGlobPathspec else { return .wholeComparison }
                return try .paths(["--no-literal-pathspecs"] + GitUnifiedDiffCommand.diffArguments(
                    base: baseSide,
                    target: targetSide,
                    paths: change.pathArguments.map(GitPath.globPathspec)
                        + GitPath.globDirectoryExclusions(change.pathArguments)
                ))
            }
            guard !change.sharesGlobPathspec, let pathspecs = GitUnifiedDiffCommand.renamePathspecs(
                oldPath: paths.old,
                newPath: paths.new,
                changedPaths: change.changedPathsBesideRename
            ) else { return .wholeComparison }
            return try .paths(
                ["--no-literal-pathspecs"]
                    + GitUnifiedDiffCommand.diffArguments(base: baseSide, target: targetSide, paths: pathspecs)
            )
        case .untracked:
            return .untracked(GitUnifiedDiffCommand.untrackedDiffArguments(path: change.displayPath))
        case .untrackedOverDeletion:
            return .placeholder
        }
    }

    /// The patches that name one of `paths` in the whole comparison's diff, run from the top level with the options
    /// of every unified diff and no pathspec, or nil when there are no paths. The diff is read as git writes it, and
    /// every other patch dropped as it is read, so a large file's patch is never held.
    private func wholeDiff(keeping paths: [String], runner: GitCommandRunner) async throws -> GitWholeDiff? {
        guard !paths.isEmpty else { return nil }
        let arguments = try GitUnifiedDiffCommand.diffArguments(base: base.diffSide, target: target.diffSide, paths: [])
        let collector = GitWholeDiffCollector(paths: paths)
        _ = try await runner.run(arguments, in: topLevel, consumer: collector.consume)
        return collector.finish()
    }

    /// Compares a commit's blob with the file on disk that replaced it outside the index.
    ///
    /// Both texts are written to a temporary directory where `GitUnifiedDiffCommand.textPaths(path:)` puts them, and
    /// `GitUnifiedDiffCommand.textArguments(path:)` compares them there, so the headers name the repository path as
    /// `git diff` would.
    func diffAgainstDisk(
        _ change: GitRawChange,
        old: String,
        new: String,
        runner: GitCommandRunner
    ) async throws -> String {
        let path = change.displayPath
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDelta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = GitUnifiedDiffCommand.textPaths(path: path)
        for (relativePath, text) in [(paths.old, old), (paths.new, new)] {
            let file = directory.appendingPathComponent(relativePath, isDirectory: false)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: file)
        }
        let arguments = GitUnifiedDiffCommand.textDiffArguments(path: path)
        return try await Self.noIndexDiff(runner.execute(arguments, in: directory), arguments: arguments, path: path)
    }

    /// Reads `git diff --no-index` output. Status 0 means the files match and status 1 that they differ, which git
    /// reports with a diff and nothing on standard error; anything else is a failure.
    static func noIndexDiff(_ result: GitProcessResult, arguments: [String], path: String) throws -> String {
        let diff = try GitCommandRunner.decode(
            result.requireSuccess(arguments, statuses: [0, 1]),
            context: "diff for \(path)"
        )
        guard result.status == 0 || (result.errorOutput.isEmpty && diff.hasPrefix("diff --git ")) else {
            throw GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: result.errorOutput.isEmpty ? "Expected a diff of \(path)." : result.errorMessage
            )
        }
        return diff
    }
}

extension GitComparisonPlan.Source {
    /// The side `GitUnifiedDiffCommand` reads this source as.
    var diffSide: GitUnifiedDiffCommand.Side {
        switch self {
        case let .commit(objectID): .commit(objectID)
        case .index: .index
        case .workingTree: .workingTree
        }
    }
}
