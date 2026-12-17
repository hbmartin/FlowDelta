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

    /// Whether git reads the index to compare it, or to list the working tree's tracked files.
    var readsIndex: Bool {
        base == .index || target == .index || target == .workingTree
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
    ///
    /// More than `limit` such files throw `GitRevisionProviderError.changedFileLimitExceeded` before any of them is
    /// compared with the change list. Then each file renamed into a directory of its old name, or out of one of its
    /// new name, notes the other changed paths there, and each change notes whether the glob pathspec of one of its
    /// paths outside ASCII selects another path the comparison changes, both in any language, as `GitRawDiff` finds
    /// them.
    func changes(runner: GitCommandRunner, limit: Int) async throws -> [GitRawChange] {
        if target == .index || target == .workingTree {
            let paths = try await GitRawDiff.unmergedPaths(
                runner.run(["ls-files", "--unmerged", "-z"], in: topLevel)
            )
            guard paths.isEmpty else { throw UnmergedIndexError(paths: paths) }
        }
        let listed = try await GitRawDiff.parse(
            runner.run(["diff"] + cachedOption + GitRawDiff.options + revisions + ["--"], in: topLevel)
        )
        var changes = listed
        if let workingTree, case .commit = base {
            changes = try await GitRawDiff.adding(untracked: workingTree.untrackedPaths(runner: runner), to: changes)
        }
        changes = changes.filter { change in
            (!change.isGitlink || change.isTypeChange) && (change.supportedOld != nil || change.supportedNew != nil)
        }
        guard changes.count <= limit else {
            throw GitRevisionProviderError.changedFileLimitExceeded(limit: limit, actual: changes.count)
        }
        return GitRawDiff.notingSharedGlobPathspecs(
            in: GitRawDiff.notingChangedPathsBesideRenames(in: changes, listed: listed),
            listed: listed
        )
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
        let goPackages = try await goPackageImports(for: changes, runner: runner, limit: limit)
        var nextText = 0
        func objectSnapshot(
            _ side: (path: String, language: SourceLanguage), _ source: Source, goPackageImportPath: String?
        ) -> SourceSnapshot {
            defer { nextText += 1 }
            return SourceSnapshot(
                path: side.path,
                revision: source.identity,
                language: side.language,
                text: texts[nextText],
                goPackageImportPath: goPackageImportPath
            )
        }
        var snapshots: [(old: SourceSnapshot?, new: SourceSnapshot?)] = []
        snapshots.reserveCapacity(changes.count)
        for change in changes {
            let old = change.supportedOld.map { objectSnapshot(
                $0,
                base,
                goPackageImportPath: goPackages.old[ExactPath($0.path)]
            ) }
            var new: SourceSnapshot?
            if let side = change.supportedNew {
                if let workingTree {
                    let snapshot = try workingTree.snapshot(path: side.path, language: side.language, limit: limit)
                    new = SourceSnapshot(
                        path: snapshot.path,
                        revision: snapshot.revision,
                        language: snapshot.language,
                        text: snapshot.text,
                        goPackageImportPath: goPackages.new[ExactPath(snapshot.path)]
                    )
                } else {
                    new = objectSnapshot(side, target, goPackageImportPath: goPackages.new[ExactPath(side.path)])
                }
            }
            snapshots.append((old, new))
        }
        // The async lets get immutable copies: sending the mutable `snapshots` into them is rejected as a data race
        // in thread-sanitized builds.
        let baseSnapshots = snapshots.compactMap(\.old)
        let targetSnapshots = snapshots.compactMap(\.new)
        async let baseReexports = supplementalScriptReexports(
            in: baseSnapshots, source: base, runner: runner, limit: limit
        )
        async let targetReexports = supplementalScriptReexports(
            in: targetSnapshots, source: target, runner: runner, limit: limit
        )
        async let baseRust = supplementalRustContext(
            in: baseSnapshots, source: base, runner: runner, limit: limit
        )
        async let targetRust = supplementalRustContext(
            in: targetSnapshots, source: target, runner: runner, limit: limit
        )
        let (reexports, rust) = try await ((baseReexports, targetReexports), (baseRust, targetRust))
        return snapshots.map {
            (
                $0.old.map { Self.attachRustContext(rust.0, to: Self.attachScriptReexports(reexports.0, to: $0)) },
                $0.new.map { Self.attachRustContext(rust.1, to: Self.attachScriptReexports(reexports.1, to: $0)) }
            )
        }
    }

    /// A `go.mod` file as `goPackageImports` finds it in a directory.
    private enum GoModuleManifest {
        /// No `go.mod` file, so the package's module is declared further up, if anywhere.
        case missing
        /// A `go.mod` file, read once, with the module path it declares, or nil when it declares none `GoModFile`
        /// accepts. Either way it ends the search: the package belongs to this module.
        case present(module: String?)
    }

    /// The import path of each Go file's package on each side of `changes`, both sides read at once.
    private func goPackageImports(
        for changes: [GitRawChange], runner: GitCommandRunner, limit: Int
    ) async throws -> (old: [ExactPath: String], new: [ExactPath: String]) {
        let old = changes.compactMap(\.supportedOld).filter { $0.language == .go }.map(\.path)
        let new = changes.compactMap(\.supportedNew).filter { $0.language == .go }.map(\.path)
        // A manifest named outside ASCII is asked for on `cat-file`'s standard input, so git is asked once how a
        // request there can end.
        let requestsEndWithNUL = (old + new).allSatisfy(GitPath.isASCII)
            ? false : await runner.batchReadsNULTerminatedRequests(in: topLevel)
        async let oldImports = goPackageImports(
            for: old, source: base, runner: runner, limit: limit, requestsEndWithNUL: requestsEndWithNUL
        )
        async let newImports = goPackageImports(
            for: new, source: target, runner: runner, limit: limit, requestsEndWithNUL: requestsEndWithNUL
        )
        return try await (oldImports, newImports)
    }

    /// The import path of each Go file's package at `paths`, from the module path of the nearest `go.mod` above it,
    /// for the files whose nearest `go.mod` declares one. Each `go.mod` is read and parsed at most once.
    ///
    /// Paths, directories and manifests are told apart by their bytes, as git tells them apart, so two spellings of
    /// one name, such as `café` with its accent precomposed and decomposed, are two directories, each with its own
    /// `go.mod`. A path is split into directories at its `/` bytes, so a name that starts with a combining mark still
    /// starts a directory of its own.
    private func goPackageImports(
        for paths: [String], source: Source, runner: GitCommandRunner, limit: Int, requestsEndWithNUL: Bool
    ) async throws -> [ExactPath: String] {
        var resolved: [ExactPath: String] = [:]
        var importPaths: [ExactPath: String] = [:]
        var manifests: [ExactPath: GoModuleManifest] = [:]
        for path in paths {
            let bytes = Array(path.utf8)
            /// A part of the path cut at its `/` bytes, which is UTF-8 as the path is.
            func text(_ range: Range<Int>) -> String {
                String(bytes: bytes[range], encoding: .utf8) ?? ""
            }
            // Where each directory above the file ends, deepest first, then the top level, which ends where it starts.
            let ends = bytes.indices.filter { bytes[$0] == UInt8(ascii: "/") }.reversed() + [0]
            let leafEnd = ends[0]
            let leafDirectory = ExactPath(text(0 ..< leafEnd))
            if let known = importPaths[leafDirectory] {
                resolved[ExactPath(path)] = known
                continue
            }
            for end in ends {
                try Task.checkCancellation()
                let manifestPath = ExactPath(end == 0 ? "go.mod" : text(0 ..< end) + "/go.mod")
                let manifest: GoModuleManifest
                if let cached = manifests[manifestPath] {
                    manifest = cached
                } else {
                    let text = try await goModuleManifest(
                        manifestPath.path,
                        source: source,
                        runner: runner,
                        limit: limit,
                        requestsEndWithNUL: requestsEndWithNUL
                    )
                    manifest = text.map { .present(module: GoModFile.modulePath(in: $0)) } ?? .missing
                    manifests[manifestPath] = manifest
                }
                guard case let .present(module) = manifest else { continue }
                if let module {
                    let relativeDirectory = text(min(end == 0 ? 0 : end + 1, leafEnd) ..< leafEnd)
                    let importPath = relativeDirectory.isEmpty ? module : module + "/" + relativeDirectory
                    resolved[ExactPath(path)] = importPath
                    importPaths[leafDirectory] = importPath
                }
                break
            }
        }
        return resolved
    }

    /// The text of the `go.mod` file at `path` on `source`, empty when it is larger than `limit` or not UTF-8, or nil
    /// when there is none.
    ///
    /// On a commit or the index, a path outside ASCII is asked for on the standard input of `cat-file --batch-check`,
    /// since Foundation on macOS would decompose it as an argument, and git names the blob by its object ID. Git reads
    /// each request up to a newline byte, so a line separator such as U+2028 is read as it is, or, with `-Z`, up to a
    /// NUL, as `requestsEndWithNUL` says. Git 2.43 added `-Z`, so an older git cannot be asked for a path outside
    /// ASCII that holds a newline, and a package under such a directory has no module.
    private func goModuleManifest(
        _ path: String, source: Source, runner: GitCommandRunner, limit: Int, requestsEndWithNUL: Bool
    ) async throws -> String? {
        switch source {
        case .workingTree:
            let url = topLevel.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (try? WorkingTreeReader(rootURL: topLevel).snapshot(path: path, language: .go, limit: limit))?.text
                ?? ""
        case .commit, .index:
            let revision = source == .index ? "" : source.identity.value
            var object = "\(revision):\(path)"
            let size: String?
            if GitPath.isASCII(path) {
                let result = try await runner.execute(["cat-file", "-s", object], in: topLevel)
                guard result.status == 0 else { return nil }
                size = String(data: result.output, encoding: .utf8)
            } else {
                let terminator = requestsEndWithNUL ? UInt8(0) : UInt8(ascii: "\n")
                guard !path.utf8.contains(terminator) else { return nil }
                let result = try await runner.execute(
                    ["cat-file", "--batch-check"] + (requestsEndWithNUL ? ["-Z"] : []),
                    in: topLevel,
                    input: Data(object.utf8) + [terminator]
                )
                // The answer is `<object ID> blob <size>`, then the terminator.
                let answer = result.output.split(separator: terminator, omittingEmptySubsequences: false).first
                let fields = answer?.split(separator: UInt8(ascii: " ")) ?? []
                guard result.status == 0, fields.count == 3, fields[1].elementsEqual("blob".utf8),
                      let objectID = String(bytes: fields[0], encoding: .utf8)
                else { return nil }
                object = objectID
                size = String(bytes: fields[2], encoding: .utf8)
            }
            let byteCount = size?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let byteCount, let count = Int(byteCount), count <= limit else { return "" }
            let result = try await runner.execute(["cat-file", "blob", object], in: topLevel)
            guard result.status == 0 else { return nil }
            guard result.output.count <= limit else { return "" }
            return String(data: result.output, encoding: .utf8) ?? ""
        }
    }
}
