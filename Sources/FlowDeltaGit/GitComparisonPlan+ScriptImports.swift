import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// Reads only module re-export headers for unchanged modules reached by a changed script file.
    func supplementalScriptReexports(
        in snapshots: [SourceSnapshot], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [String: [MemberModuleImport]] {
        let scripts = snapshots.filter { $0.language == .typescript || $0.language == .javascript }
        guard !scripts.isEmpty else { return [:] }
        // Bound Git paths probed, bytes per source file and rounds of re-export traversal.
        var remaining = 192
        var seen = Set(scripts.map(\.path))
        var pending = scripts.flatMap(Self.scriptImportCandidates).filter { !seen.contains($0) }
        var reexports: [String: [MemberModuleImport]] = [:]
        for _ in 0 ..< 6 where !pending.isEmpty && remaining > 0 {
            try Task.checkCancellation()
            let paths = Array(Set(pending)).sorted().prefix(remaining).filter { seen.insert($0).inserted }
            remaining -= paths.count
            let texts = try await scriptImportTexts(paths, source: source, runner: runner, limit: min(limit, 16384))
            pending = []
            for (path, text) in texts {
                guard let language = SourceLanguage(path: path) else { continue }
                let exports = MemberImports.scriptReexports(in: text, language: language, path: path)
                guard !exports.isEmpty else { continue }
                reexports[path] = exports
                pending += exports.flatMap { MemberImports.scriptCandidatePaths(for: $0.module, importedBy: path) }
                    .filter { !seen.contains($0) }
            }
        }
        return reexports
    }

    static func attachScriptReexports(_ available: [String: [MemberModuleImport]], to snapshot: SourceSnapshot)
        -> SourceSnapshot
    {
        guard !available.isEmpty, snapshot.language == .typescript || snapshot.language == .javascript
        else { return snapshot }
        var relevant: [String: [MemberModuleImport]] = [:]
        var pending = scriptImportCandidates(snapshot)
        while let path = pending.popLast() {
            guard relevant[path] == nil, let exports = available[path] else { continue }
            relevant[path] = exports
            pending += exports.flatMap { MemberImports.scriptCandidatePaths(for: $0.module, importedBy: path) }
        }
        guard !relevant.isEmpty else { return snapshot }
        return SourceSnapshot(
            path: snapshot.path,
            revision: snapshot.revision,
            language: snapshot.language,
            text: snapshot.text,
            goPackageImportPath: snapshot.goPackageImportPath,
            scriptModuleReexports: relevant
        )
    }

    private static func scriptImportCandidates(_ snapshot: SourceSnapshot) -> [String] {
        let statements = MemberImports.moduleImports(in: snapshot.text, language: snapshot.language)
            + MemberImports.scriptReexports(in: snapshot.text, language: snapshot.language, path: snapshot.path)
        return statements.flatMap { MemberImports.scriptCandidatePaths(for: $0.module, importedBy: snapshot.path) }
    }

    private func scriptImportTexts(
        _ paths: [String], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [(String, String)] {
        if source == .workingTree {
            let reader = WorkingTreeReader(rootURL: topLevel)
            return paths.compactMap { path in
                guard let language = SourceLanguage(path: path),
                      let snapshot = try? reader.snapshot(path: path, language: language, limit: limit)
                else { return nil }
                return (path, snapshot.text)
            }
        }
        let safePaths = paths.filter { !$0.contains(where: \.isNewline) }
        guard !safePaths.isEmpty else { return [] }
        let revision = source == .index ? "" : source.identity.value
        let requests = safePaths.map { "\(revision):\($0)\n" }.joined()
        do {
            let descriptions = try await runner.run(
                ["cat-file", "--batch-check"],
                in: topLevel,
                input: Data(requests.utf8)
            )
            let lines = String(data: descriptions, encoding: .utf8)?.split(whereSeparator: \.isNewline) ?? []
            guard lines.count == safePaths.count else { return [] }
            let blobs = zip(safePaths, lines).compactMap { path, line -> GitBlobRequest? in
                let fields = line.split(separator: " ")
                guard fields.count == 3, fields[1] == "blob", let count = Int(fields[2]), count <= limit else {
                    return nil
                }
                return GitBlobRequest(objectID: String(fields[0]), path: path)
            }
            let objects = try await GitObjectBatch(runner: runner, repositoryURL: topLevel).texts(
                for: blobs,
                limit: limit
            )
            return zip(blobs.map(\.path), objects).map { ($0, $1) }
        } catch let error where !(error is CancellationError) {
            // Optional visibility evidence cannot make a valid source comparison fail.
            return []
        }
    }
}
