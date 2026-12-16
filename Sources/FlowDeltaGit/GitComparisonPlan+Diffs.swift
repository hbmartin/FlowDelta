import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// Runs `git diff -U0` for each change from the top level, at most eight at a time, and returns the diffs in
    /// change order. `GitUnifiedDiffCommand` builds each command, without the global option that the runner's
    /// environment already sets.
    ///
    /// An untracked file is compared with `/dev/null` through `git diff --no-index`. A file the index no longer tracks
    /// gets an empty placeholder here, and `diffAgainstDisk` once its texts are read.
    func unifiedDiffs(for changes: [GitRawChange], runner: GitCommandRunner) async throws -> [String] {
        let (baseSide, targetSide) = (base.diffSide, target.diffSide)
        let topLevel = topLevel
        return try await changes.concurrentMap(maximumConcurrency: Self.maximumConcurrentDiffs) { change in
            switch change.origin {
            case .diff:
                let arguments = try GitUnifiedDiffCommand.diffArguments(
                    base: baseSide,
                    target: targetSide,
                    paths: change.pathArguments
                )
                return try await GitCommandRunner.decode(
                    runner.run(arguments, in: topLevel),
                    context: "diff for \(change.displayPath)"
                )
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
    /// Both texts are written to a temporary directory as `a/<path>` and `b/<path>`, and `git diff --no-index
    /// --no-prefix` compares them there, so the headers name the repository path as `git diff` would.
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
        for (side, text) in [("a", old), ("b", new)] {
            let file = directory.appendingPathComponent("\(side)/\(path)", isDirectory: false)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: file)
        }
        let arguments = ["diff"] + GitUnifiedDiffCommand.options
            + ["--no-index", "--no-prefix", "--", "a/\(path)", "b/\(path)"]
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
