/// How a coverage path was matched to a changed file.
public enum CoveragePathMatchKind: String, Codable, CaseIterable, Sendable {
    /// A spelling of the coverage path is the repository-relative path.
    case exact
    /// The coverage path is the configured root followed by the repository-relative path.
    case root
    /// One path's components end the other's, by at least two components, and no other pairing explains either
    /// path as well.
    case suffix
}

/// A changed file and the coverage paths recorded for it.
public struct CoveragePathMatch: Codable, Hashable, Sendable {
    /// The repository-relative target path.
    public let path: String
    /// Every spelling of the file the coverage tools wrote, such as `./src/x.ts` and `/repo/src/x.ts`, sorted. Their
    /// records are merged.
    public let coveragePaths: [String]
    public let kind: CoveragePathMatchKind

    public init(path: String, coveragePaths: [String], kind: CoveragePathMatchKind) {
        self.path = path
        self.coveragePaths = coveragePaths.sorted()
        self.kind = kind
    }
}

/// Which coverage paths each changed file resolved to, and why the others did not resolve.
public struct CoveragePathResolution: Hashable, Sendable {
    /// One match per resolved path, sorted by path.
    public let matches: [CoveragePathMatch]
    /// One diagnostic per unresolved path, sorted by path and ID.
    public let diagnostics: [CoverageDiagnostic]
    private let coverageByPath: [String: FileCoverage]

    init(matches: [CoveragePathMatch], diagnostics: [CoverageDiagnostic], coverageByPath: [String: FileCoverage]) {
        self.matches = matches.sorted { $0.path < $1.path }
        self.diagnostics = diagnostics.sorted { ($0.path, $0.id) < ($1.path, $1.id) }
        self.coverageByPath = coverageByPath
    }

    public func match(for path: String) -> CoveragePathMatch? {
        matches.first { $0.path == path }
    }

    /// The records of every coverage path matched to `path`, merged under `path`, or nil when it did not resolve.
    public func coverage(for path: String) -> FileCoverage? {
        coverageByPath[path]
    }
}

/// Matches repository-relative paths to the paths a coverage tool wrote, which may be absolute, relative to another
/// directory, or Go import paths.
///
/// Paths compare by components, after `\` becomes `/`, empty and `.` components are dropped and `..` removes the
/// component before it. A coverage path that starts with `root` is read without it, unless it already names a
/// changed file as written. Coverage paths that then name the same file, such as `./src/x.ts`, `src/x.ts` and
/// `/repo/src/x.ts` under the root `/repo`, are one file and their records merge.
///
/// Each changed file takes the coverage file with the same components. Failing that, it takes a unique suffix
/// match: the shorter path's components end the longer one's, sharing at least two components, and neither path
/// shares more with another candidate, so `a/x.go` takes `/r/a/x.go` and leaves `/r/b/x.go` to `b/x.go`. A file
/// name alone never matches, and a coverage file that best matches a file already resolved is not reused. A path
/// left with no match, or with several, becomes a diagnostic.
public struct CoveragePathResolver: Hashable, Sendable {
    /// The fewest trailing components a suffix match must share.
    static let minimumSharedComponents = 2

    /// A prefix coverage paths carry before the repository-relative path, such as the checkout's absolute path or
    /// a Go module path.
    public let root: String?

    public init(root: String? = nil) {
        self.root = root
    }

    public func resolve(_ paths: [String], in coverage: CoverageData) -> CoveragePathResolution {
        var componentsByPath: [String: [String]] = [:]
        for path in paths where !path.isEmpty {
            componentsByPath[path] = Self.components(path)
        }
        let targets = componentsByPath.map { CoverageTarget(path: $0.key, components: $0.value) }
            .sorted { $0.path < $1.path }
        let files = spellings(of: coverage, targetComponents: Set(componentsByPath.values))
        let fileIndex = Dictionary(
            files.enumerated().map { ($1.components, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var resolved: [String: (file: Int, kind: CoveragePathMatchKind)] = [:]
        var used = Set<Int>()
        for target in targets {
            guard let index = fileIndex[target.components], used.insert(index).inserted else { continue }
            resolved[target.path] = (index, files[index].hasPlainSpelling ? .exact : .root)
        }
        var suffix = CoverageSuffixMatching(targets: targets, files: files, resolved: Set(resolved.keys), used: used)
        let diagnostics = suffix.run()
        for (path, index) in suffix.matches {
            resolved[path] = (index, .suffix)
        }
        var coverageByPath: [String: FileCoverage] = [:]
        let matches = resolved.map { path, match in
            let file = files[match.file]
            coverageByPath[path] = FileCoverage(
                path: path,
                lines: file.records.flatMap(\.lines),
                branches: file.records.flatMap(\.branches)
            )
            return CoveragePathMatch(path: path, coveragePaths: file.keys, kind: match.kind)
        }
        return CoveragePathResolution(matches: matches, diagnostics: diagnostics, coverageByPath: coverageByPath)
    }

    /// The coverage files grouped by the file their paths name, sorted by components.
    private func spellings(of coverage: CoverageData, targetComponents: Set<[String]>) -> [CoverageFile] {
        let rootComponents = root.map(Self.components) ?? []
        var files: [[String]: CoverageFile] = [:]
        for record in coverage.files {
            let plain = Self.components(record.path)
            let underRoot = !rootComponents.isEmpty && plain.count > rootComponents.count
                && plain.starts(with: rootComponents)
            let components = underRoot && !targetComponents.contains(plain)
                ? Array(plain.dropFirst(rootComponents.count))
                : plain
            guard !components.isEmpty else { continue }
            files[components, default: CoverageFile(components: components)].add(
                record,
                plain: components == plain
            )
        }
        return files.values.sorted { $0.components.lexicographicallyPrecedes($1.components) }
    }

    /// The path's components after `\` becomes `/`, without empty or `.` components, and with each `..` removing
    /// the component before it.
    static func components(_ path: String) -> [String] {
        var components: [String] = []
        for component in path.split(whereSeparator: { $0 == "/" || $0 == "\\" }) where component != "." {
            if component == "..", let last = components.last, last != ".." {
                components.removeLast()
            } else {
                components.append(String(component))
            }
        }
        return components
    }

    /// How many components two paths share when the shorter one's components end the longer one's, or nil.
    static func sharedSuffix(_ lhs: [String], _ rhs: [String]) -> Int? {
        let shared = min(lhs.count, rhs.count)
        return shared > 0 && lhs.suffix(shared).elementsEqual(rhs.suffix(shared)) ? shared : nil
    }
}

struct CoverageTarget {
    let path: String
    let components: [String]
}

/// The coverage records whose paths name one file.
struct CoverageFile {
    let components: [String]
    private(set) var keys: [String] = []
    private(set) var records: [FileCoverage] = []
    /// Whether some spelling named the file without the root removed.
    private(set) var hasPlainSpelling = false

    mutating func add(_ record: FileCoverage, plain: Bool) {
        keys.append(record.path)
        records.append(record)
        hasPlainSpelling = hasPlainSpelling || plain
    }
}
