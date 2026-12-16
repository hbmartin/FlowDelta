/// How a coverage path was matched to a changed file.
public enum CoveragePathMatchKind: String, Codable, CaseIterable, Sendable {
    /// A spelling of the coverage path is the repository-relative path.
    case exact
    /// The coverage path is a configured root's prefix followed by the rest of the path within the root's
    /// directory.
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

    /// The records of every coverage path matched to `path`, merged under `path` with their source digests, or nil
    /// when it did not resolve.
    public func coverage(for path: String) -> FileCoverage? {
        coverageByPath[path]
    }
}

/// A prefix coverage paths carry before a path within the repository, and the repository directory it stands for.
///
/// A checkout's absolute path, or the path of a Go module at the repository's root, stands for the repository's
/// root. A Go module in a subdirectory stands for that directory: under the prefix `example.com/tools` and the
/// directory `tools`, the coverage path `example.com/tools/gen/a.go` reads as `tools/gen/a.go`.
///
/// A root with a directory, or an exclusive root, says where the files under its prefix are, so
/// `CoveragePathResolver` reads every path it leads in that directory and matches it there only. Any other root at
/// the repository's root only strips its prefix, so a path it leads that names a changed file as written stays as
/// written, and one that names no changed file may still match by suffix.
public struct CoverageRoot: Hashable, Sendable {
    /// What coverage paths carry first, such as `/ci/checkout` or `example.com/m`. It compares by components, as
    /// coverage paths do, so a prefix without components, such as `/`, matches nothing. It is read as the path it
    /// leads is: with `/` alone when the path is read as Git reads it, so `/ci/repo\copy` leads
    /// `/ci/repo\copy/src\foo.swift` and leaves `src\foo.swift`, and with `\` too when `\` also separates the path,
    /// so `C:\ci` leads `C:\ci\src\foo.swift` and leaves `src/foo.swift`. A path read as Git reads it may also
    /// separate with `/` the folders the prefix separates with `\`, so `tools\checkout` leads
    /// `tools/checkout/src/foo.swift` too, and leaves `src/foo.swift`.
    public let prefix: String
    /// The repository-relative directory the prefix stands for, or the empty string for the repository's root. A
    /// directory without components, such as `.`, also stands for the repository's root. Like a changed file's
    /// path, it is separated by `/` alone: a `\` is part of a folder's name.
    public let directory: String
    /// Whether the root says where the files under its prefix are even when its directory is the repository's root,
    /// as a mapping given explicitly does, such as the command line's `/ci/checkout=`. A path it leads then matches
    /// only the changed file with the components it reads as, never by suffix, and never as written. A root with a
    /// directory always says where its files are, whatever this holds.
    public let isExclusive: Bool

    /// A root whose prefix stands for `directory`, by default the repository's root.
    ///
    /// - Parameter exclusive: Whether paths under the prefix match only where the root places them, even when
    ///   `directory` is the repository's root. See `isExclusive`.
    public init(prefix: String, directory: String = "", exclusive: Bool = false) {
        self.prefix = prefix
        self.directory = directory
        isExclusive = exclusive
    }
}

/// Matches repository-relative paths to the paths a coverage tool wrote, which may be absolute, relative to another
/// directory, or Go import paths.
///
/// Paths compare by components, after empty and `.` components are dropped and `..` removes the component before
/// it. A changed file is a repository path, which Git separates with `/` alone: a `\` is part of a file name there,
/// so `src\foo.swift` and `src/foo.swift` are different files. A coverage path is read the same way first, and that
/// reading stands when it names a changed file, as written or under a root, or when it may match by suffix a changed
/// file whose name holds a `\`, so `/ci/src/odd\name.swift` stays for `src/odd\name.swift` and is not given to
/// `src/odd/name.swift`. Otherwise `\` also separates its components, as tools on Windows write them, so
/// `C:\ci\src\foo.swift` can match `src/foo.swift`. A path that starts with a drive, such as `C:/` or `c:\`, is
/// always read that way, since `\` separates every Windows path: `C:/ci/src/odd\name.swift` is `src/odd/name.swift`'s
/// coverage. A path without a `\` names the same components either way, so its Git reading stands. Each reading
/// reads the roots' prefixes as it reads the path, and the Git reading also reads them with `\` as a separator, so
/// `tools\checkout` leads `tools/checkout/src/foo.swift`. Without `matchesBySuffix`, the host has already matched
/// coverage to repository paths, so a coverage path is read only as Git reads it, and a `\` in it never separates.
///
/// A coverage path takes the root whose prefix components lead its own and leave at least one more: of several, the
/// root whose prefix leads the most of its components, then, in either reading, one whose prefix leads the path as
/// written, with `/` alone, over one that leads it only once a `\` separates, and then the first given. So of
/// `/ci/repo\copy` and `/ci/repo/copy`, the second takes `/ci/repo/copy/file.swift` and `C:/ci/repo/copy/src\x.swift`
/// in either order. The path is then read as the root's directory followed by the rest of the path. Under a root at
/// the repository's root that is not exclusive, a path that already names a changed file as written stays as written.
/// Coverage paths that then name the same file, such as `./src/x.ts`, `src/x.ts` and `/repo/src/x.ts` under the root
/// `/repo`, are one file and their records merge.
///
/// Each changed file takes the coverage file with the same components. Failing that, it takes a unique suffix
/// match: the shorter path's components end the longer one's, sharing at least two components, and neither path
/// shares more with another candidate, so `a/x.go` takes `/r/a/x.go` and leaves `/r/b/x.go` to `b/x.go`. A file
/// name alone never matches, and a coverage file that best matches a file already resolved is not reused. A
/// coverage file read under a root with a directory, or under an exclusive root, is where that root says, so it
/// matches only the changed file with its components, never by suffix. A path left with no match, or with several,
/// becomes a diagnostic. Without `matchesBySuffix`, a changed file takes only the coverage file with its
/// components, read as Git reads them.
public struct CoveragePathResolver: Hashable, Sendable {
    /// The fewest trailing components a suffix match must share.
    static let minimumSharedComponents = 2

    /// The prefixes coverage paths carry, each with the repository directory it stands for.
    public let roots: [CoverageRoot]
    /// Whether a changed file no coverage file names exactly may take one by a unique suffix. A host turns it off
    /// when it has already matched coverage to repository paths, so each coverage path is then read as the
    /// repository path it spells, separated by `/` alone as Git separates it, and a `\` in it is part of a name:
    /// coverage for `src\foo.swift` is never given to `src/foo.swift`.
    public let matchesBySuffix: Bool

    /// The prefix of the first root that stands for the repository's root, such as the checkout's absolute path or
    /// a Go module path, or nil without one. Prefer `roots`, which this leaves the other roots out of.
    public var root: String? {
        roots.first { Self.components($0.directory, splittingBackslashes: false).isEmpty }?.prefix
    }

    public init(roots: [CoverageRoot], matchesBySuffix: Bool = true) {
        self.roots = roots
        self.matchesBySuffix = matchesBySuffix
    }

    /// A resolver with `root`, when given, as the one root, standing for the repository's root.
    public init(root: String? = nil, matchesBySuffix: Bool = true) {
        self.init(roots: root.map { [CoverageRoot(prefix: $0)] } ?? [], matchesBySuffix: matchesBySuffix)
    }

    public func resolve(_ paths: [String], in coverage: CoverageData) -> CoveragePathResolution {
        resolveCountingSuffixWork(paths, in: coverage).resolution
    }

    /// Resolves `paths` as `resolve(_:in:)` does, and counts the work matching by suffix took: the components the
    /// coverage paths walked among the changed files' components, and the changed files it gathered or examined
    /// for them. Tests bound it to show that the work grows with the paths' components, not with how many changed
    /// files share a suffix. It also counts the nodes of the trees of changed files' components it built, one for
    /// each distinct suffix of a changed file in a tree, so tests can show which trees it left unbuilt.
    package func resolveCountingSuffixWork(
        _ paths: [String],
        in coverage: CoverageData
    ) -> (resolution: CoveragePathResolution, suffixWork: Int, suffixTreeNodes: Int) {
        var suffixWork = 0
        var componentsByPath: [String: [String]] = [:]
        for path in paths where !path.isEmpty {
            componentsByPath[path] = Self.components(path, splittingBackslashes: false)
        }
        let targets = componentsByPath.map { CoverageTarget(path: $0.key, components: $0.value) }
            .sorted { $0.path < $1.path }
        // A tree of only the changed files whose names hold a `\`, which are few if any.
        let backslashed = SuffixTree(targets.filter { $0.path.contains("\\") })
        var suffixTreeNodes = backslashed.nodeCount
        let files = spellings(of: coverage, targetComponents: Set(componentsByPath.values), backslashed: backslashed)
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
        let diagnostics: [CoverageDiagnostic]
        if resolved.count == targets.count {
            // Every changed file has its coverage, so no file is left to match by suffix or to diagnose.
            diagnostics = []
        } else if matchesBySuffix {
            var suffix = CoverageSuffixMatching(
                targets: targets, files: files, resolved: Set(resolved.keys), used: used
            )
            diagnostics = suffix.run()
            suffixWork = suffix.work
            suffixTreeNodes += suffix.treeNodes
            for (path, index) in suffix.matches {
                resolved[path] = (index, .suffix)
            }
        } else {
            diagnostics = targets.filter { resolved[$0.path] == nil }.map { .unmatched($0.path) }
        }
        var coverageByPath: [String: FileCoverage] = [:]
        let matches = resolved.map { path, match in
            let file = files[match.file]
            coverageByPath[path] = FileCoverage(path: path, merging: file.records)
            return CoveragePathMatch(path: path, coveragePaths: file.keys, kind: match.kind)
        }
        return (
            CoveragePathResolution(matches: matches, diagnostics: diagnostics, coverageByPath: coverageByPath),
            suffixWork,
            suffixTreeNodes
        )
    }

    /// The coverage files grouped by the file their paths name, sorted by components. `backslashed` holds the
    /// changed files whose names hold a `\`.
    private func spellings(
        of coverage: CoverageData,
        targetComponents: Set<[String]>,
        backslashed: SuffixTree
    ) -> [CoverageFile] {
        let rootComponents = roots.compactMap(RootComponents.init)
        var files: [[String]: CoverageFile] = [:]
        for record in coverage.files {
            var reading = Self.reading(
                record.path,
                splittingBackslashes: false,
                among: rootComponents,
                targets: targetComponents
            )
            // A `\` is a separator only when the path, read with `/` alone as Git reads it, names no changed file
            // and cannot match by suffix one whose name holds a `\`, and never when the host matched coverage to
            // repository paths and turned suffix matching off. Any other changed file the Git reading may match by
            // suffix, the Windows reading matches as well or better, and under a root that says where its files
            // are, the file a path names matches nothing by suffix. A path that starts with a drive is a Windows
            // path, whose `\` always separates. A path without a `\` has the same components either way, and both
            // readings rank the roots that lead them alike, so its Git reading stands.
            if matchesBySuffix, record.path.contains("\\"),
               Self.startsWithDrive(record.path) || !targetComponents.contains(reading.components)
               && (reading.root?.isAuthoritative == true || !backslashed.sharesSuffix(
                   with: reading.components,
                   atLeast: Self.minimumSharedComponents
               ))
            {
                reading = Self.reading(
                    record.path,
                    splittingBackslashes: true,
                    among: rootComponents,
                    targets: targetComponents
                )
            }
            let components = reading.components
            guard !components.isEmpty else { continue }
            files[components, default: CoverageFile(components: components)].add(
                record,
                plain: reading.root == nil,
                authoritative: reading.root?.isAuthoritative == true
            )
        }
        return files.values.sorted { $0.components.lexicographicallyPrecedes($1.components) }
    }

    /// The file the coverage path `path` names, read with `\` as a separator or not, and the root it was read
    /// under, if any, whose prefix is read the same way. Under a root at the repository's root that is not
    /// exclusive, a path that names a changed file as written stays as written.
    private static func reading(
        _ path: String,
        splittingBackslashes: Bool,
        among roots: [RootComponents],
        targets: Set<[String]>
    ) -> (components: [String], root: RootComponents?) {
        let plain = components(path, splittingBackslashes: splittingBackslashes)
        let written = splittingBackslashes ? components(path, splittingBackslashes: false) : plain
        var leading = root(leading: plain, written: written, splittingBackslashes: splittingBackslashes, among: roots)
        if leading?.root.isAuthoritative == false, targets.contains(plain) {
            leading = nil
        }
        return (leading.map { $0.root.directory + plain.dropFirst($0.prefixCount) } ?? plain, leading?.root)
    }

    /// The root whose prefix leads `components` with the most components, and how many components its prefix leads,
    /// or nil when no root's prefix leads them and leaves at least one more.
    ///
    /// Components read with `\` as a separator take a prefix read the same way. Components read as Git reads them
    /// take a prefix read either way, since `/` may separate the folders a prefix separates with `\`, as
    /// `tools/checkout/src/foo.swift` separates those of `tools\checkout`. Of the two readings of a prefix that holds
    /// a `\`, only one can lead them: a component that holds a `\` never equals one split at `\`. Of roots that lead
    /// as many components, one whose prefix, read with `/` alone, leads `written`, the path's own components read as
    /// Git reads them, wins over one whose prefix leads them only split at `\`, whichever way `components` were read,
    /// so `/ci/repo/copy` takes `/ci/repo/copy/file.swift` from `/ci/repo\copy` in either reading; of several still,
    /// the first given wins.
    private static func root(
        leading components: [String],
        written: [String],
        splittingBackslashes: Bool,
        among roots: [RootComponents]
    ) -> (root: RootComponents, prefixCount: Int)? {
        func count(_ prefix: [String], in components: [String]) -> Int {
            !prefix.isEmpty && components.count > prefix.count && components.starts(with: prefix) ? prefix.count : 0
        }
        // A root ranks by the components its prefix leads, then by whether it leads the path as written.
        var best: (root: RootComponents, prefixCount: Int, rank: (Int, Int))?
        for root in roots {
            let asWritten = count(root.gitPrefix, in: written)
            let leads = count(root.windowsPrefix, in: components)
            let prefixCount = splittingBackslashes ? leads : max(asWritten, leads)
            let rank = (prefixCount, asWritten > 0 ? 1 : 0)
            if prefixCount > 0, best.map({ rank > $0.rank }) ?? true {
                best = (root, prefixCount, rank)
            }
        }
        return best.map { ($0.root, $0.prefixCount) }
    }

    /// Whether `path` starts with a drive, such as `C:\` or `c:/`, as only a path a tool on Windows wrote does.
    static func startsWithDrive(_ path: String) -> Bool {
        var bytes = path.utf8.makeIterator()
        guard let drive = bytes.next(), let colon = bytes.next(), let separator = bytes.next() else { return false }
        // Setting bit 5 lowers an ASCII capital letter and leaves a lowercase one as it is.
        return (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(drive | 0x20) && colon == UInt8(ascii: ":")
            && (separator == UInt8(ascii: "/") || separator == UInt8(ascii: "\\"))
    }

    /// The path's components, separated by `/` and, unless `splittingBackslashes` is false, by `\`, without empty
    /// or `.` components, and with each `..` removing the component before it.
    static func components(_ path: String, splittingBackslashes: Bool = true) -> [String] {
        var components: [String] = []
        let parts = path.split(whereSeparator: { $0 == "/" || splittingBackslashes && $0 == "\\" })
        for component in parts where component != "." {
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

/// A coverage root's prefix and directory as components.
private struct RootComponents {
    /// The prefix separated by `/` alone, which leads a coverage path read as Git reads it.
    let gitPrefix: [String]
    /// The prefix separated by `/` and `\`, which leads a coverage path read as tools on Windows write it, and one
    /// read as Git reads it that separates the same folders with `/`.
    let windowsPrefix: [String]
    let directory: [String]
    /// Whether the root says where the files under its prefix are: it has a directory, or it is exclusive.
    let isAuthoritative: Bool

    /// The components of `root`, or nil when its prefix has none either way, which no path should be read under.
    /// A prefix without components one way leads no path read that way.
    init?(_ root: CoverageRoot) {
        gitPrefix = CoveragePathResolver.components(root.prefix, splittingBackslashes: false)
        windowsPrefix = CoveragePathResolver.components(root.prefix)
        guard !gitPrefix.isEmpty || !windowsPrefix.isEmpty else { return nil }
        // The directory is a repository directory, which Git separates with `/` alone, as it does changed files.
        directory = CoveragePathResolver.components(root.directory, splittingBackslashes: false)
        isAuthoritative = root.isExclusive || !directory.isEmpty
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
    /// Whether some spelling named the file as written, without a root.
    private(set) var hasPlainSpelling = false
    /// Whether some spelling was read under a root with a directory or an exclusive root, which says where the
    /// file is, so the file matches only the changed file with its components and is never offered to another by
    /// suffix.
    private(set) var isAuthoritative = false

    mutating func add(_ record: FileCoverage, plain: Bool, authoritative: Bool) {
        keys.append(record.path)
        records.append(record)
        hasPlainSpelling = hasPlainSpelling || plain
        isAuthoritative = isAuthoritative || authoritative
    }
}
