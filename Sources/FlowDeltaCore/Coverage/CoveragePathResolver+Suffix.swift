/// The suffix tier of `CoveragePathResolver`: pairs the changed files the earlier tiers left with the coverage
/// files they left.
struct CoverageSuffixMatching {
    /// The most other changed files an ambiguity diagnostic names; it counts the rest.
    static let listedRivals = 3

    let targets: [CoverageTarget]
    let files: [CoverageFile]
    /// The changed files an earlier tier resolved.
    let resolved: Set<String>
    /// The coverage files an earlier tier, or this one, took.
    private(set) var used: Set<Int>
    /// Each changed file this tier resolved, with the coverage file it took.
    private(set) var matches: [String: Int] = [:]
    /// The components coverage files walked in the tree, and the changed files gathered or examined for them.
    private(set) var work = 0
    /// The nodes of the tree of the changed files' components, or 0 when it was not built.
    private(set) var treeNodes = 0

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
        // Every changed file a coverage file explains best, sorted once: a target's rivals are the others, and its
        // diagnostic names only the first few of them, so thousands of files tied on one coverage file cost a
        // sort, not a list of every rival for each of them.
        var pathsByFile: [Int: [String]] = [:]
        for (path, indexes) in topFiles {
            for index in indexes {
                pathsByFile[index, default: []].append(path)
            }
        }
        pathsByFile = pathsByFile.mapValues { $0.sorted() }
        for target in targets where !resolved.contains(target.path) {
            let indexes = topFiles[target.path] ?? []
            guard let index = indexes.first else {
                pending.append(target)
                continue
            }
            // The target is among the changed files its one best coverage file explains best.
            let tied = pathsByFile[index] ?? []
            if indexes.count > 1 {
                diagnostics.append(.ambiguous(target.path, coveragePaths: indexes.flatMap { files[$0].keys }))
            } else if tied.count > 1 {
                let named = tied.lazy.filter { $0 != target.path }.prefix(Self.listedRivals)
                diagnostics.append(.ambiguous(
                    target.path,
                    coveragePaths: files[index].keys,
                    otherPaths: Array(named),
                    otherCount: tied.count - 1
                ))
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
    /// already resolved. A coverage file placed by a root with a directory, or by an exclusive root, is not
    /// scored: it is where the root says.
    ///
    /// Two paths share a suffix only when one path's components end the other's, so a coverage file walks the
    /// changed files' components from the end, as a tree, along its own: the changed files that end on the way
    /// are suffixes of it, and when it walks all its components, every changed file below is longer and ends
    /// with it. The work grows with the paths' components, not with how many changed files share a file name. The
    /// tree hands out the changed files at or below a node as one slice, and knows whether they hold a resolved
    /// file, so a coverage file that best matches a resolved file is set aside without gathering the files below.
    ///
    /// Without a coverage file to score, no changed file has a candidate, so it builds no tree.
    private mutating func score() {
        guard files.indices.contains(where: { !used.contains($0) && !files[$0].isAuthoritative }) else { return }
        let tree = SuffixTree(targets) { resolved.contains(targets[$0].path) }
        treeNodes = tree.nodeCount
        for (index, file) in files.enumerated() where !used.contains(index) && !file.isAuthoritative {
            let count = file.components.count
            var node = SuffixTree.root
            var depth = 0
            var deepestEnding: (depth: Int, node: Int)?
            for component in file.components.reversed() {
                guard let next = tree.child(of: node, named: component) else { break }
                node = next
                depth += 1
                work += 1
                if depth == 1, count > 1 {
                    // A changed file that is only this file name shares nothing else with the coverage file.
                    noteNameOnly(index, for: tree.targets(endingAt: node))
                } else if depth > 1, depth < count, !tree.targets(endingAt: node).isEmpty {
                    deepestEnding = (depth, node)
                }
            }
            let top: ArraySlice<Int>
            let holdsResolved: Bool
            let best: Int
            if depth == count, count == 1 {
                // The coverage path is only a file name, which every changed file with that name ends with.
                noteNameOnly(index, for: tree.targets(below: node))
                continue
            } else if depth == count, count > 1 {
                (top, holdsResolved, best) = (tree.targets(below: node), tree.holdsResolvedTarget(below: node), count)
            } else if let deepestEnding {
                top = tree.targets(endingAt: deepestEnding.node)
                holdsResolved = tree.holdsResolvedTarget(endingAt: deepestEnding.node)
                best = deepestEnding.depth
            } else {
                continue
            }
            if holdsResolved {
                claimed.insert(index)
                continue
            }
            work += top.count
            for target in top {
                viable[targets[target].path, default: []].append((index, best))
            }
        }
    }

    /// Records that coverage file `index` shares only its file name with each unresolved changed file in `targets`.
    private mutating func noteNameOnly(_ index: Int, for targets: ArraySlice<Int>) {
        work += targets.count
        for target in targets where !resolved.contains(self.targets[target].path) {
            nameOnly[self.targets[target].path, default: []].append(index)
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

/// The changed files' components, last first, as a tree: each node is a suffix that some changed file ends with.
///
/// The changed files are numbered depth first, each node's own files before those of the nodes below it, so the
/// files that end at a node, and those that end at it or below it, are each a contiguous run of that numbering. The
/// tree hands a run out as a slice, and counts the resolved files before each position of the numbering, so it
/// tells whether a run holds a resolved file without walking the nodes below.
struct SuffixTree {
    static let root = 0

    private var children: [[String: Int]] = [[:]]
    /// The changed files, by index into the targets, numbered depth first in the order the tree added them.
    private var order: [Int] = []
    /// Where each node's run starts in `order`: the files that end at the node, then those below it.
    private var starts: [Int] = []
    /// How many changed files end at each node.
    private var endingCounts: [Int] = []
    /// How many changed files end at each node or below it.
    private var belowCounts: [Int] = []
    /// How many resolved changed files `order` holds before each of its positions, and in all.
    private var resolvedBefore: [Int] = [0]

    /// The tree of `targets`, which knows which of them are already resolved.
    init(_ targets: [CoverageTarget], resolved: (Int) -> Bool = { _ in false }) {
        var parents = [Self.root]
        var childOrder: [[Int]] = [[]]
        var ending: [[Int]] = [[]]
        for (index, target) in targets.enumerated() {
            var node = Self.root
            for component in target.components.reversed() {
                if let next = children[node][component] {
                    node = next
                    continue
                }
                let next = children.count
                children.append([:])
                childOrder.append([])
                ending.append([])
                parents.append(node)
                children[node][component] = next
                childOrder[node].append(next)
                node = next
            }
            ending[node].append(index)
        }
        // A node is added after its parent, so counting from the last node adds every child to its parent after
        // the child's own children, and numbering from the first node places every parent before its children.
        endingCounts = ending.map(\.count)
        belowCounts = endingCounts
        for node in children.indices.dropFirst().reversed() {
            belowCounts[parents[node]] += belowCounts[node]
        }
        starts = Array(repeating: 0, count: children.count)
        order = Array(repeating: 0, count: targets.count)
        for node in children.indices {
            var next = starts[node]
            for target in ending[node] {
                order[next] = target
                next += 1
            }
            for child in childOrder[node] {
                starts[child] = next
                next += belowCounts[child]
            }
        }
        resolvedBefore.reserveCapacity(order.count + 1)
        for target in order {
            resolvedBefore.append(resolvedBefore[resolvedBefore.count - 1] + (resolved(target) ? 1 : 0))
        }
    }

    /// The nodes other than the root: one for each distinct suffix of a changed file's components.
    var nodeCount: Int {
        children.count - 1
    }

    func child(of node: Int, named component: String) -> Int? {
        children[node][component]
    }

    /// Whether `components` and some changed file share at least `minimum` trailing components, the shorter path's
    /// components ending the longer one's: a changed file ends on the way along `components`, or `components` ends
    /// at a node, below which every changed file ends with them.
    func sharesSuffix(with components: [String], atLeast minimum: Int) -> Bool {
        var node = Self.root
        var depth = 0
        for component in components.reversed() {
            guard let next = child(of: node, named: component) else { return false }
            node = next
            depth += 1
            if depth >= minimum, endingCounts[node] > 0 {
                return true
            }
        }
        return depth >= minimum
    }

    /// The changed files whose components are exactly `node`'s suffix.
    func targets(endingAt node: Int) -> ArraySlice<Int> {
        order[starts[node] ..< starts[node] + endingCounts[node]]
    }

    /// The changed files at `node` and every node below it.
    func targets(below node: Int) -> ArraySlice<Int> {
        order[starts[node] ..< starts[node] + belowCounts[node]]
    }

    /// Whether a changed file whose components are exactly `node`'s suffix is resolved.
    func holdsResolvedTarget(endingAt node: Int) -> Bool {
        holdsResolvedTarget(from: starts[node], count: endingCounts[node])
    }

    /// Whether a changed file at `node` or below it is resolved.
    func holdsResolvedTarget(below node: Int) -> Bool {
        holdsResolvedTarget(from: starts[node], count: belowCounts[node])
    }

    private func holdsResolvedTarget(from start: Int, count: Int) -> Bool {
        resolvedBefore[start + count] > resolvedBefore[start]
    }
}
