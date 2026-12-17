/// The paths of a comparison's change list, as `git diff --raw` lists them, each once by its bytes and sorted by
/// them, so that the paths a pathspec could select are found by binary search rather than by comparing the pathspec
/// with every path.
struct GitListedPaths {
    /// The paths, sorted by their bytes.
    private let sorted: [[UInt8]]
    /// The paths of each byte count, sorted by their bytes.
    private let byCount: [Int: [[UInt8]]]

    /// The old and new paths of `changes`, whatever their language.
    init(_ changes: [GitRawChange]) {
        self.init(changes.flatMap { [$0.oldPath, $0.newPath].compactMap(\.self) })
    }

    /// The old and new paths of `changes` that satisfy `isIncluded`, which reads each path once.
    init(_ changes: [GitRawChange], including isIncluded: (String) -> Bool) {
        var paths: [String] = []
        for change in changes {
            if let path = change.oldPath, isIncluded(path) {
                paths.append(path)
            }
            if let path = change.newPath, isIncluded(path) {
                paths.append(path)
            }
        }
        self.init(paths)
    }

    private init(_ paths: [String]) {
        var seen = Set<[UInt8]>()
        sorted = paths.map { Array($0.utf8) }
            .filter { seen.insert($0).inserted }
            .sorted { $0.lexicographicallyPrecedes($1) }
        byCount = Dictionary(grouping: sorted, by: \.count)
    }

    /// Whether `path` is one of the paths.
    func contains(_ path: [UInt8]) -> Bool {
        let index = Self.partition(sorted, sorted.indices) { !$0.lexicographicallyPrecedes(path) }
        return index < sorted.endIndex && sorted[index] == path
    }

    /// The paths that start with the bytes of `prefix`, sorted by their bytes.
    func paths(startingWith prefix: String) -> ArraySlice<[UInt8]> {
        paths(startingWith: Array(prefix.utf8))
    }

    /// The paths that start with `prefix`, sorted by their bytes.
    func paths(startingWith prefix: [UInt8]) -> ArraySlice<[UInt8]> {
        let start = Self.partition(sorted, sorted.indices) { !$0.lexicographicallyPrecedes(prefix) }
        let end = Self.partition(sorted, start ..< sorted.endIndex) { !$0.starts(with: prefix) }
        return sorted[start ..< end]
    }

    /// Whether the wildcards of the glob pathspec of `path`, as `GitPath.globSelects(_:_:from:)` reads them, select
    /// one of the paths other than `own`, or nil when finding out would take more than `budget` steps, which it uses
    /// up.
    ///
    /// The paths of as many bytes as `path` are walked as a trie, by binary search: each of the pattern's ASCII
    /// bytes keeps the paths with that byte there, and each of its wildcards splits them by their byte there, other
    /// than `/`. A step is one group of paths split off, one byte of the pattern followed, or one path compared
    /// directly once few are left.
    func globSelectsAnother(_ path: [UInt8], besides own: [[UInt8]], budget: inout Int) -> Bool? {
        guard let paths = byCount[path.count] else { return false }
        // Each range holds the paths that agree with the pattern in their first `depth` bytes, all the same bytes.
        var pending = [(range: paths.indices, depth: 0)]
        while var (range, depth) = pending.popLast() {
            budget -= 1
            while range.count > Self.directComparisons, path[depth] < 0x80 {
                budget -= 1
                let byte = path[depth]
                let start = Self.partition(paths, range) { $0[depth] >= byte }
                range = start ..< Self.partition(paths, start ..< range.upperBound) { $0[depth] > byte }
                depth += 1
            }
            if range.count <= Self.directComparisons {
                budget -= range.count
                guard budget >= 0 else { return nil }
                let selected = paths[range].contains { other in
                    GitPath.globSelects(path, other, from: depth) && !own.contains(other)
                }
                if selected {
                    return true
                }
                continue
            }
            guard budget >= 0 else { return nil }
            var start = range.lowerBound
            while start < range.upperBound {
                let byte = paths[start][depth]
                let end = Self.partition(paths, start ..< range.upperBound) { $0[depth] > byte }
                if byte != UInt8(ascii: "/") {
                    pending.append((start ..< end, depth + 1))
                }
                start = end
            }
        }
        return false
    }

    /// How few paths `globSelectsAnother(_:besides:budget:)` compares directly rather than splitting further.
    private static let directComparisons = 8

    /// The first index of `range` in `paths` whose path satisfies `predicate`, which holds for every path after one
    /// that satisfies it, or the range's end when none does.
    private static func partition(
        _ paths: [[UInt8]],
        _ range: Range<Int>,
        _ predicate: ([UInt8]) -> Bool
    ) -> Int {
        var (low, high) = (range.lowerBound, range.upperBound)
        while low < high {
            let middle = low + (high - low) / 2
            if predicate(paths[middle]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }
}
