/// How a coverage path was matched to a changed file.
public enum CoveragePathMatchKind: String, Codable, CaseIterable, Sendable {
    /// The coverage path is the repository-relative path.
    case exact
    /// The coverage path is the configured root followed by the repository-relative path.
    case root
    /// One path's components end the other's, and no other pairing explains either path as well.
    case suffix
}

/// A changed file and the coverage path recorded for it.
public struct CoveragePathMatch: Codable, Hashable, Sendable {
    /// The repository-relative target path.
    public let path: String
    /// The path as the coverage tool wrote it.
    public let coveragePath: String
    public let kind: CoveragePathMatchKind

    public init(path: String, coveragePath: String, kind: CoveragePathMatchKind) {
        self.path = path
        self.coveragePath = coveragePath
        self.kind = kind
    }
}

/// Which coverage path each changed file resolved to, and why the others did not resolve.
public struct CoveragePathResolution: Hashable, Sendable {
    /// One match per resolved path, sorted by path.
    public let matches: [CoveragePathMatch]
    /// One diagnostic per unresolved path, sorted by path and ID.
    public let diagnostics: [CoverageDiagnostic]

    public func match(for path: String) -> CoveragePathMatch? {
        matches.first { $0.path == path }
    }
}

/// Matches repository-relative paths to the paths a coverage tool wrote, which may be absolute, relative to another
/// directory, or Go import paths.
///
/// Each path tries, in order: the same path; the coverage path with `root` removed from its front; and a unique
/// suffix match on path components, where the shorter path's components end the longer one's. A suffix pair counts
/// only when neither path shares more components with another candidate, so `a/x.go` takes `/r/a/x.go` and leaves
/// `/r/x.go` to `x.go`. Paths compare after `\` becomes `/` and empty and `.` components are dropped. A coverage
/// path matches at most one changed file, and a path left with no match or several becomes a diagnostic.
public struct CoveragePathResolver: Hashable, Sendable {
    /// A prefix coverage paths carry before the repository-relative path, such as the checkout's absolute path or
    /// a Go module path.
    public let root: String?

    public init(root: String? = nil) {
        self.root = root
    }

    public func resolve(_ paths: [String], in coverage: CoverageData) -> CoveragePathResolution {
        var pending = Set(paths.filter { !$0.isEmpty }).sorted()
        var unused = Set(coverage.files.map(\.path))
        var matches: [CoveragePathMatch] = []
        var diagnostics: [CoverageDiagnostic] = []
        let rootComponents = root.map(Self.components) ?? []
        let prefixTiers: [(CoveragePathMatchKind, ([String]) -> [String]?)] = [
            (.exact, { $0 }),
            (.root, { components in
                guard !rootComponents.isEmpty, components.starts(with: rootComponents) else { return nil }
                return Array(components.dropFirst(rootComponents.count))
            })
        ]
        for (kind, strip) in prefixTiers {
            var keysByPath: [[String]: [String]] = [:]
            for key in unused.sorted() {
                if let stripped = strip(Self.components(key)) {
                    keysByPath[stripped, default: []].append(key)
                }
            }
            var unresolved: [String] = []
            for path in pending {
                let keys = keysByPath[Self.components(path)] ?? []
                if keys.count == 1 {
                    matches.append(CoveragePathMatch(path: path, coveragePath: keys[0], kind: kind))
                    unused.remove(keys[0])
                } else if keys.count > 1 {
                    diagnostics.append(.ambiguous(path, coveragePaths: keys))
                    unused.subtract(keys)
                } else {
                    unresolved.append(path)
                }
            }
            pending = unresolved
        }
        let suffix = suffixMatches(pending, keys: unused.sorted())
        return CoveragePathResolution(
            matches: (matches + suffix.matches).sorted { $0.path < $1.path },
            diagnostics: (diagnostics + suffix.diagnostics).sorted { ($0.path, $0.id) < ($1.path, $1.id) }
        )
    }

    /// Pairs paths with coverage paths whose components end the same way. A pair counts only when the coverage path
    /// shares no more components with any other changed file, and each path keeps its pairs that share the most.
    private func suffixMatches(
        _ paths: [String],
        keys: [String]
    ) -> (matches: [CoveragePathMatch], diagnostics: [CoverageDiagnostic]) {
        let pathComponents = Dictionary(uniqueKeysWithValues: paths.map { ($0, Self.components($0)) })
        let pathsByName = Dictionary(grouping: paths) { pathComponents[$0]?.last ?? "" }
        var scoresByPath: [String: [(key: String, score: Int)]] = [:]
        var keyBest: [String: Int] = [:]
        for key in keys {
            let components = Self.components(key)
            guard let name = components.last else { continue }
            for path in pathsByName[name] ?? [] {
                guard let candidate = pathComponents[path] else { continue }
                let shared = min(candidate.count, components.count)
                guard candidate.suffix(shared).elementsEqual(components.suffix(shared)) else { continue }
                scoresByPath[path, default: []].append((key, shared))
                keyBest[key] = max(keyBest[key] ?? 0, shared)
            }
        }
        var topKeys: [String: [String]] = [:]
        var pathsByTopKey: [String: [String]] = [:]
        for path in paths {
            let viable = (scoresByPath[path] ?? []).filter { $0.score == keyBest[$0.key] }
            let top = viable.map(\.score).max()
            let keys = viable.filter { $0.score == top }.map(\.key).sorted()
            topKeys[path] = keys
            for key in keys {
                pathsByTopKey[key, default: []].append(path)
            }
        }
        var matches: [CoveragePathMatch] = []
        var diagnostics: [CoverageDiagnostic] = []
        for path in paths {
            let keys = topKeys[path] ?? []
            guard let key = keys.first else {
                diagnostics.append(.unmatched(path))
                continue
            }
            let rivals = (pathsByTopKey[key] ?? []).filter { $0 != path }
            if keys.count > 1 {
                diagnostics.append(.ambiguous(path, coveragePaths: keys))
            } else if !rivals.isEmpty {
                diagnostics.append(.ambiguous(path, coveragePath: key, otherPaths: rivals))
            } else {
                matches.append(CoveragePathMatch(path: path, coveragePath: key, kind: .suffix))
            }
        }
        return (matches, diagnostics)
    }

    /// The path's components after `\` becomes `/`, without empty or `.` components.
    static func components(_ path: String) -> [String] {
        path.split { $0 == "/" || $0 == "\\" }.map(String.init).filter { $0 != "." }
    }
}
