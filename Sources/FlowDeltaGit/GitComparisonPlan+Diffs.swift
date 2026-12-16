import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// Runs `git diff -U0` for each change from the top level, at most eight at a time, and returns the diffs in
    /// change order. `GitUnifiedDiffCommand` builds each command, without the global option that the runner's
    /// environment already sets, and each diff keeps only the change's own patch, as
    /// `GitUnifiedDiffCommand.patch(in:path:oldPath:)` reads it: a path also names the files under a directory of
    /// that name, so a file replaced by a directory, or a directory by a file, would otherwise carry their patches.
    ///
    /// A file renamed between commits or the index is diffed by naming its file on each side, as
    /// `GitUnifiedDiffCommand.renameArguments` does, so its diff pairs the paths as the comparison did: given only the
    /// two paths, git can pair the old one with a file in a directory that took its place. Git still reads the paths'
    /// attributes, so their diff driver chooses the algorithm and whether the file is binary, as in a diff of the
    /// paths, and compares the two sides' modes, so a renamed file made executable keeps that change. Git cannot name
    /// a file in the working tree so, and a file renamed there is diffed by its paths.
    ///
    /// An untracked file is compared with `/dev/null` through `git diff --no-index`. A file the index no longer tracks
    /// gets an empty placeholder here, and `diffAgainstDisk` once its texts are read.
    func unifiedDiffs(for changes: [GitRawChange], runner: GitCommandRunner) async throws -> [String] {
        let (baseSide, targetSide) = (base.diffSide, target.diffSide)
        let topLevel = topLevel
        return try await changes.concurrentMap(maximumConcurrency: Self.maximumConcurrentDiffs) { change in
            switch change.origin {
            case .diff:
                if let paths = change.renamedPaths, let arguments = try GitUnifiedDiffCommand.renameDiffArguments(
                    base: baseSide,
                    target: targetSide,
                    oldPath: paths.old,
                    newPath: paths.new
                ) {
                    return try await GitCommandRunner.decode(
                        runner.run(arguments, in: topLevel),
                        context: "diff for \(change.displayPath)"
                    )
                }
                let arguments = try GitUnifiedDiffCommand.diffArguments(
                    base: baseSide,
                    target: targetSide,
                    paths: change.pathArguments
                )
                let output = try await GitCommandRunner.decode(
                    runner.run(arguments, in: topLevel),
                    context: "diff for \(change.displayPath)"
                )
                return GitUnifiedDiffCommand.patch(in: output, path: change.displayPath, oldPath: change.oldPath)
            case .untracked:
                let arguments = GitUnifiedDiffCommand.untrackedDiffArguments(path: change.displayPath)
                return try await Self.noIndexDiff(
                    runner.execute(arguments, in: topLevel),
                    arguments: arguments,
                    path: change.displayPath
                )
            case .untrackedOverDeletion:
                return ""
            }
        }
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
