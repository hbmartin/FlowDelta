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
    /// Reads the target's files when the target is the working tree.
    let workingTree: WorkingTreeReader?

    /// Resolves each endpoint to a commit object ID, base first, and finds the working tree's top level when the
    /// target needs it.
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
        guard target == .workingTree else {
            return GitComparisonPlan(base: base, target: target, workingTree: nil)
        }
        var root = try await runner.string(
            ["rev-parse", "--show-toplevel"],
            in: repositoryURL,
            context: "working tree root"
        )
        if root.hasSuffix("\n") {
            root.removeLast()
        }
        let reader = WorkingTreeReader(rootURL: URL(fileURLWithPath: root, isDirectory: true))
        return GitComparisonPlan(base: base, target: target, workingTree: reader)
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
    func changes(runner: GitCommandRunner, repositoryURL: URL) async throws -> [GitRawChange] {
        var changes = try await GitRawDiff.parse(
            runner.run(["diff"] + cachedOption + GitRawDiff.options + revisions + ["--"], in: repositoryURL)
        )
        if let workingTree, case .commit = base {
            changes += try await workingTree.untrackedPaths(runner: runner).map(GitRawChange.untracked)
        }
        return changes.filter { change in
            !change.isGitlink && (change.supportedOld != nil || change.supportedNew != nil)
        }
    }

    /// Reads both sides of every change, in order: object database sides through one batch, then working tree files.
    func snapshots(
        for changes: [GitRawChange],
        runner: GitCommandRunner,
        repositoryURL: URL,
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
        let texts = try await GitObjectBatch(runner: runner, repositoryURL: repositoryURL)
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

    /// Runs `git diff -U0` for each change, at most eight at a time, and returns the diffs in change order.
    ///
    /// An untracked file is compared with `/dev/null` through `git diff --no-index`, which exits with status 1 when the
    /// two differ.
    func unifiedDiffs(
        for changes: [GitRawChange],
        runner: GitCommandRunner,
        repositoryURL: URL
    ) async throws -> [String] {
        let selection = cachedOption + revisions
        let root = workingTree?.rootURL ?? repositoryURL
        return try await changes.concurrentMap(maximumConcurrency: Self.maximumConcurrentDiffs) { change in
            let data = if change.isUntracked {
                try await runner.run(
                    ["diff", "-U0", "--no-color", "--no-index", "--", "/dev/null"] + change.pathArguments,
                    in: root,
                    acceptedStatuses: [0, 1]
                )
            } else {
                try await runner.run(
                    ["diff", "-U0", "--no-color", "--find-renames"] + selection + ["--"] + change.pathArguments,
                    in: repositoryURL
                )
            }
            return try GitCommandRunner.decode(data, context: "diff for \(change.displayPath)")
        }
    }
}
