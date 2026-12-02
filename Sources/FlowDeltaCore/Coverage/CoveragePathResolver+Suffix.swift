/// The suffix tier of `CoveragePathResolver`: pairs the changed files the earlier tiers left with the coverage
/// files they left.
struct CoverageSuffixMatching {
    let targets: [CoverageTarget]
    let files: [CoverageFile]
    /// The changed files an earlier tier resolved.
    let resolved: Set<String>
    /// The coverage files an earlier tier, or this one, took.
    private(set) var used: Set<Int>
    /// Each changed file this tier resolved, with the coverage file it took.
    private(set) var matches: [String: Int] = [:]

    /// Each unresolved changed file's best coverage files, as candidates that share at least two components.
    private var viable: [String: [(file: Int, score: Int)]] = [:]
    /// Each unresolved changed file's coverage files that share only its file name.
    private var nameOnly: [String: [Int]] = [:]
    /// Coverage files whose best match is a changed file an earlier tier resolved.
    private var claimed = Set<Int>()

    init(targets: [CoverageTarget], files: [CoverageFile], resolved: Set<String>, used: Set<Int>) {
        self.targets = targets
        self.files = files
        self.resolved = resolved
        self.used = used
    }

    /// Resolves what it can and returns a diagnostic for every other changed file the earlier tiers left.
    mutating func run() -> [CoverageDiagnostic] {
        score()
        var pending: [CoverageTarget] = []
        var diagnostics: [CoverageDiagnostic] = []
        let topFiles = topFilesByPath()
        var pathsByFile: [Int: [String]] = [:]
        for (path, indexes) in topFiles {
            for index in indexes {
                pathsByFile[index, default: []].append(path)
            }
        }
        for target in targets where !resolved.contains(target.path) {
            let indexes = topFiles[target.path] ?? []
            guard let index = indexes.first else {
                pending.append(target)
                continue
            }
            let rivals = (pathsByFile[index] ?? []).filter { $0 != target.path }
            if indexes.count > 1 {
                diagnostics.append(.ambiguous(target.path, coveragePaths: indexes.flatMap { files[$0].keys }))
            } else if !rivals.isEmpty {
                diagnostics.append(.ambiguous(target.path, coveragePaths: files[index].keys, otherPaths: rivals))
            } else {
                matches[target.path] = index
                used.insert(index)
            }
        }
        for target in pending {
            let near = (nameOnly[target.path] ?? []).filter { !used.contains($0) && !claimed.contains($0) }
            diagnostics.append(near.isEmpty
                ? .unmatched(target.path)
                : .nameOnly(target.path, coveragePaths: near.flatMap { files[$0].keys }))
        }
        return diagnostics
    }

    /// Scores every unused coverage file against the changed files with its file name. A coverage file counts
    /// only for the changed files it shares the most components with, and not at all when one of those is
    /// already resolved.
    private mutating func score() {
        let targetsByName = Dictionary(grouping: targets) { $0.components.last ?? "" }
        for (index, file) in files.enumerated() where !used.contains(index) {
            guard let name = file.components.last else { continue }
            var scored: [(path: String, score: Int)] = []
            for target in targetsByName[name] ?? [] {
                guard let shared = CoveragePathResolver.sharedSuffix(target.components, file.components) else {
                    continue
                }
                if shared >= CoveragePathResolver.minimumSharedComponents {
                    scored.append((target.path, shared))
                } else if !resolved.contains(target.path) {
                    nameOnly[target.path, default: []].append(index)
                }
            }
            guard let best = scored.map(\.score).max() else { continue }
            let top = scored.filter { $0.score == best }
            if top.contains(where: { resolved.contains($0.path) }) {
                claimed.insert(index)
                continue
            }
            for candidate in top {
                viable[candidate.path, default: []].append((index, best))
            }
        }
    }

    /// Each unresolved changed file's viable coverage files that share the most components with it.
    private func topFilesByPath() -> [String: [Int]] {
        viable.mapValues { candidates in
            let best = candidates.map(\.score).max()
            return candidates.filter { $0.score == best }.map(\.file).sorted()
        }
    }
}
