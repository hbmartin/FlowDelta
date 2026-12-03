import FlowDeltaCore
import Foundation

/// A revision spec resolved against a repository: where each side is read from, and the git commands that compare
/// them.
struct GitComparisonPlan: Sendable {
    /// The source one side of the comparison is read from.
    enum Source: Equatable, Sendable {
        /// A commit, by its full object ID.
        case commit(String)
        case index
        case workingTree

        var identity: RevisionIdentity {
            switch self {
            case let .commit(objectID): RevisionIdentity(objectID)
            case .index: .index
            case .workingTree: .workingTree
            }
        }
    }

    /// How many `git diff -U0` processes run at once.
    static let maximumConcurrentDiffs = 8

    let base: Source
    let target: Source
    /// The repository's top level. Every command after the revisions resolve runs here, because the paths git prints
    /// are relative to it.
    let topLevel: URL
    /// Reads the target's files when the target is the working tree.
    let workingTree: WorkingTreeReader?

    /// Resolves each endpoint to a commit object ID, base first, then finds the repository's top level.
    static func resolve(
        _ spec: RevisionSpec,
        runner: GitCommandRunner,
        repositoryURL: URL
    ) async throws -> GitComparisonPlan {
        let base = try await source(spec.base, context: "base revision", runner: runner, repositoryURL: repositoryURL)
        let target = try await source(
            spec.target,
            context: "target revision",
            runner: runner,
            repositoryURL: repositoryURL
        )
        let topLevel = try await runner.topLevel(of: repositoryURL)
        return GitComparisonPlan(
            base: base,
            target: target,
            topLevel: topLevel,
            workingTree: target == .workingTree ? WorkingTreeReader(rootURL: topLevel) : nil
        )
    }

    private static func source(
        _ endpoint: RevisionEndpoint,
        context: String,
        runner: GitCommandRunner,
        repositoryURL: URL
    ) async throws -> Source {
        switch endpoint {
        case let .commit(revision):
            try await .commit(runner.resolveCommit(revision, in: repositoryURL, context: context))
        case let .mergeBase(first, second):
            try await .commit(runner.mergeBase(first, second, in: repositoryURL, context: context))
        case .index:
            .index
        case .workingTree:
            .workingTree
        }
    }

    /// `--cached` when the target is the index, so `git diff` compares a commit with the index.
    var cachedOption: [String] {
        target == .index ? ["--cached"] : []
    }

    /// The commits `git diff` compares; the index and working tree are implied by the options.
    var revisions: [String] {
        [base, target].compactMap { source in
            guard case let .commit(objectID) = source else { return nil }
            return objectID
        }
    }

    /// Lists changed files whose old or new path has a supported language, skipping submodule commits. A commit
    /// compared with the working tree also lists untracked files that are not ignored.
    func changes(runner: GitCommandRunner) async throws -> [GitRawChange] {
        if target == .index || target == .workingTree {
            let paths = try await GitRawDiff.unmergedPaths(
                runner.run(["ls-files", "--unmerged", "-z"], in: topLevel)
            )
            guard paths.isEmpty else { throw UnmergedIndexError(paths: paths) }
        }
        var changes = try await GitRawDiff.parse(
            runner.run(["diff"] + cachedOption + GitRawDiff.options + revisions + ["--"], in: topLevel)
        )
        if let workingTree, case .commit = base {
            changes = try await GitRawDiff.adding(untracked: workingTree.untrackedPaths(runner: runner), to: changes)
        }
        return changes.filter { change in
            (!change.isGitlink || change.isTypeChange) && (change.supportedOld != nil || change.supportedNew != nil)
        }
    }

    /// Reads both sides of every change and its unified diff, in change order.
    ///
    /// The snapshots and the `git diff` runs proceed together, and a snapshot error wins over a diff error. A file
    /// the index no longer tracks is diffed once both of its texts are read.
    func fileComparisons(
        for changes: [GitRawChange],
        runner: GitCommandRunner,
        limit: Int
    ) async throws -> [FileComparison] {
        async let snapshots = snapshots(for: changes, runner: runner, limit: limit)
        async let diffs = unifiedDiffs(for: changes, runner: runner)
        // Awaiting the snapshots first makes their error win; leaving the scope then cancels the diffs.
        let sides = try await snapshots
        var unifiedDiffs = try await diffs
        for (index, change) in changes.enumerated() where change.origin == .untrackedOverDeletion {
            unifiedDiffs[index] = try await diffAgainstDisk(
                change,
                old: sides[index].old?.text ?? "",
                new: sides[index].new?.text ?? "",
                runner: runner
            )
        }
        return zip(sides, unifiedDiffs).map { side, diff in
            FileComparison(old: side.old, new: side.new, unifiedDiff: diff)
        }
    }

    /// Reads both sides of every change, in order: object database sides through one batch, then working tree files.
    func snapshots(
        for changes: [GitRawChange],
        runner: GitCommandRunner,
        limit: Int
    ) async throws -> [(old: SourceSnapshot?, new: SourceSnapshot?)] {
        let newFromObjects = target != .workingTree
        var requests: [GitBlobRequest] = []
        for change in changes {
            if let old = change.supportedOld {
                requests.append(GitBlobRequest(objectID: change.oldObjectID, path: old.path))
            }
            if newFromObjects, let new = change.supportedNew {
                requests.append(GitBlobRequest(objectID: change.newObjectID, path: new.path))
            }
        }
        let texts = try await GitObjectBatch(runner: runner, repositoryURL: topLevel)
            .texts(for: requests, limit: limit)
        var nextText = 0
        func objectSnapshot(_ side: (path: String, language: SourceLanguage), _ source: Source) -> SourceSnapshot {
            defer { nextText += 1 }
            return SourceSnapshot(
                path: side.path,
                revision: source.identity,
                language: side.language,
                text: texts[nextText]
            )
        }
        var snapshots: [(old: SourceSnapshot?, new: SourceSnapshot?)] = []
        snapshots.reserveCapacity(changes.count)
        for change in changes {
            let old = change.supportedOld.map { objectSnapshot($0, base) }
            var new: SourceSnapshot?
            if let side = change.supportedNew {
                if let workingTree {
                    new = try workingTree.snapshot(path: side.path, language: side.language, limit: limit)
                } else {
                    new = objectSnapshot(side, target)
                }
            }
            snapshots.append((old, new))
        }
        return snapshots
    }
}
