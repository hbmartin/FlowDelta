import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    typealias ScriptExportSurface = (
        reexports: [MemberModuleImport],
        localNames: Set<String>,
        localExports: [String: String]
    )

    /// Reads export headers from unchanged modules reached by a changed script file.
    func supplementalScriptReexports(
        in snapshots: [SourceSnapshot], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [String: ScriptExportSurface] {
        let scripts = snapshots.filter { $0.language == .typescript || $0.language == .javascript }
        guard !scripts.isEmpty else { return [:] }
        // Bound Git paths probed, bytes per source file and rounds of re-export traversal.
        var remaining = 192
        var seen = Set(scripts.map(\.path))
        var pending = scripts.flatMap(Self.scriptImportCandidates).filter { !seen.contains($0) }
        var surfaces: [String: ScriptExportSurface] = [:]
        for _ in 0 ..< 6 where !pending.isEmpty && remaining > 0 {
            try Task.checkCancellation()
            let paths = Array(Set(pending)).sorted().prefix(remaining).filter { seen.insert($0).inserted }
            remaining -= paths.count
            let texts = try await optionalSourceTexts(paths, source: source, runner: runner, limit: min(limit, 16384))
            pending = []
            for (path, text) in texts {
                guard let language = SourceLanguage(path: path) else { continue }
                let surface = MemberImports.scriptExportSurface(in: text, language: language, path: path)
                guard !surface.reexports.isEmpty || !surface.localNames.isEmpty else { continue }
                surfaces[path] = surface
                pending += surface.reexports.flatMap { MemberImports.scriptCandidatePaths(
                    for: $0.module,
                    importedBy: path
                ) }
                .filter { !seen.contains($0) }
            }
        }
        return surfaces
    }

    static func attachScriptReexports(_ available: [String: ScriptExportSurface], to snapshot: SourceSnapshot)
        -> SourceSnapshot
    {
        guard !available.isEmpty, snapshot.language == .typescript || snapshot.language == .javascript
        else { return snapshot }
        var relevant: [String: ScriptExportSurface] = [:]
        var pending = scriptImportCandidates(snapshot)
        while let path = pending.popLast() {
            guard relevant[path] == nil, let surface = available[path] else { continue }
            relevant[path] = surface
            pending += surface.reexports
                .flatMap { MemberImports.scriptCandidatePaths(for: $0.module, importedBy: path) }
        }
        guard !relevant.isEmpty else { return snapshot }
        let explicit = relevant.filter { !$0.value.localNames.isEmpty }
        return snapshot.with(
            scriptModuleReexports: relevant.filter { !$0.value.reexports.isEmpty }.mapValues(\.reexports),
            scriptModuleExplicitExports: explicit.isEmpty ? nil : explicit.mapValues { $0.localNames.sorted() },
            scriptModuleLocalExports: explicit.isEmpty ? nil : explicit.mapValues(\.localExports)
        )
    }

    private static func scriptImportCandidates(_ snapshot: SourceSnapshot) -> [String] {
        snapshot.scriptDependencies.flatMap { MemberImports.scriptCandidatePaths(
            for: $0.module,
            importedBy: snapshot.path
        ) }
    }

    /// The texts of the paths that exist on a comparison side and fit the byte limit, in the order asked, stopping
    /// after `maximumTexts` of them when given. Paths that do not exist cost a lookup and no read.
    func optionalSourceTexts(
        _ paths: [String],
        source: Source,
        runner: GitCommandRunner,
        limit: Int,
        fallbackLanguage: SourceLanguage? = nil,
        maximumTexts: Int? = nil
    ) async throws -> [(String, String)] {
        try await optionalSourceBatch(
            paths,
            source: source,
            runner: runner,
            limit: limit,
            fallbackLanguage: fallbackLanguage,
            maximumTexts: maximumTexts ?? paths.count
        ).texts
    }

    struct OptionalSourceBatch {
        var verified: Set<String> = []
        var existing: Set<String> = []
        var texts: [(String, String)] = []
        var deferred: [String: DeferredSourceText] = [:]
    }

    enum DeferredSourceText {
        case workingTree
        case blob(GitBlobRequest)
    }

    /// Module discovery also needs to know whether an unreadable alternate file exists.
    func optionalSourceBatch(
        _ paths: [String],
        source: Source,
        runner: GitCommandRunner,
        limit: Int,
        fallbackLanguage: SourceLanguage?,
        maximumTexts: Int,
        retainDeferredTexts: Bool = false
    ) async throws -> OptionalSourceBatch {
        if source == .workingTree {
            let reader = WorkingTreeReader(rootURL: topLevel)
            var batch = OptionalSourceBatch(verified: Set(paths))
            for path in paths {
                if batch.texts.count < maximumTexts,
                   let language = SourceLanguage(path: path) ?? fallbackLanguage,
                   let snapshot = try? reader.snapshot(path: path, language: language, limit: limit)
                {
                    batch.texts.append((path, snapshot.text))
                    batch.existing.insert(path)
                } else {
                    let url = topLevel.appendingPathComponent(path)
                    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if values?.isRegularFile == true || values?.isSymbolicLink == true {
                        batch.existing.insert(path)
                        if retainDeferredTexts, batch.texts.count >= maximumTexts {
                            batch.deferred[path] = .workingTree
                        }
                    }
                }
            }
            return batch
        }
        let safePaths = paths.filter { !$0.contains(where: \.isNewline) }
        guard !safePaths.isEmpty else { return .init() }
        let revision = source == .index ? "" : source.identity.value
        let requests = safePaths.map { "\(revision):\($0)\n" }.joined()
        var batch = OptionalSourceBatch()
        do {
            let descriptions = try await runner.run(
                ["cat-file", "--batch-check"],
                in: topLevel,
                input: Data(requests.utf8)
            )
            let lines = String(data: descriptions, encoding: .utf8)?.split(whereSeparator: \.isNewline) ?? []
            guard lines.count == safePaths.count else { return .init() }
            batch.verified = Set(safePaths)
            let blobs = zip(safePaths, lines).compactMap { path, line -> GitBlobRequest? in
                let fields = line.split(separator: " ")
                guard fields.count == 3, fields[1] == "blob", let count = Int(fields[2]) else { return nil }
                batch.existing.insert(path)
                guard count <= limit else { return nil }
                return GitBlobRequest(objectID: String(fields[0]), path: path)
            }
            let selected = blobs.prefix(maximumTexts)
            if retainDeferredTexts {
                batch.deferred = Dictionary(uniqueKeysWithValues: blobs.dropFirst(selected.count).map {
                    ($0.path, .blob($0))
                })
            }
            guard !selected.isEmpty else { return batch }
            let objects = try await GitObjectBatch(runner: runner, repositoryURL: topLevel).texts(
                for: Array(selected), limit: limit
            )
            batch.texts = Array(zip(selected.map(\.path), objects))
            return batch
        } catch let error where !(error is CancellationError) {
            // Optional visibility evidence cannot make a valid source comparison fail.
            return batch
        }
    }
}
