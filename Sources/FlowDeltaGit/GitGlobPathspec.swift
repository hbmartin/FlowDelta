/// The glob pathspec of a changed path outside ASCII, as `GitPath.globPathspec(_:)` makes it, with the exclusions of
/// `GitPath.globDirectoryExclusions(_:)`, and the other paths a diff by it selects beside the change's own: a path its
/// wildcards select, as `GitPath.globSelects(_:_:)` says, a path that reads as its pattern does, and a path under a
/// directory of that name when one of the change's own paths lies there too, so that the diff does not leave it
/// out. Paths are compared by their bytes.
struct GitGlobPathspec {
    /// The bytes of the path, whose wildcards select the paths of as many bytes.
    let path: [UInt8]
    /// The bytes of its pattern, `GitPath.globPattern(_:)`, which git also compares with a path literally.
    let pattern: [UInt8]
    /// The bytes of the directory named as the pattern reads, with its `/`, when one of the change's own paths lies
    /// there, so that the diff does not leave it out; otherwise nil.
    let directory: [UInt8]?
    /// The bytes of the change's own paths, which a diff of the change selects anyway.
    let own: [[UInt8]]

    /// The globs of the paths of `change` outside ASCII, in the order of their bytes.
    static func globs(of change: GitRawChange) -> [GitGlobPathspec] {
        let own = change.pathArguments
        let ownBytes = own.map { Array($0.utf8) }
        return own.filter { !GitPath.isASCII($0) }.map { path in
            let pattern = GitPath.globPattern(path)
            return GitGlobPathspec(
                path: Array(path.utf8),
                pattern: Array(pattern.utf8),
                directory: GitPath.globDirectoryHolds(path, oneOf: own) ? Array((pattern + "/").utf8) : nil,
                own: ownBytes
            )
        }
    }

    /// For each of `globs`, the globs of one change, whether one of them selects one of the old or new paths of
    /// `changes` other than the change's own. One pass over the paths compares each path that `paths(readBy:)` of
    /// all the globs reads with each glob of a change not yet found to select one, so that a path of another byte
    /// count costs a glance at its count, which a native string knows.
    static func selectAnother(_ globs: [[GitGlobPathspec]], amongPathsOf changes: [GitRawChange]) -> [Bool] {
        let reads = paths(readBy: Array(globs.joined()))
        var selected = globs.map { _ in false }
        var undecided = globs.indices.filter { !globs[$0].isEmpty }
        func compare(_ path: String?) {
            guard let path, reads(path) else { return }
            var found = false
            for index in undecided where globs[index].contains(where: { $0.selects(path) }) {
                selected[index] = true
                found = true
            }
            if found {
                undecided.removeAll { selected[$0] }
            }
        }
        for change in changes where !undecided.isEmpty {
            compare(change.oldPath)
            compare(change.newPath)
        }
        return selected
    }

    /// Whether this selects `other` and it is not one of the change's own paths. The bytes of a native string are
    /// read where they lie, and only those of a bridged one are copied.
    private func selects(_ other: String) -> Bool {
        other.utf8.withContiguousStorageIfAvailable(selects)
            ?? Array(other.utf8).withUnsafeBufferPointer(selects)
    }

    private func selects(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        let selected = count == path.count && GitPath.globSelects(path, bytes)
            || count == pattern.count && bytes.elementsEqual(pattern)
            || directory.map { bytes.starts(with: $0) } == true
        return selected && !own.contains { bytes.elementsEqual($0) }
    }

    /// Whether this selects one of `paths` other than the change's own, found by binary search, or true when the
    /// search takes more than `budget` steps, which it uses up, as `GitListedPaths.globSelectsAnother` counts them.
    /// `paths` need hold only the paths of as many bytes as the path or its pattern and, when the directory is not
    /// nil, the paths under it.
    func selectsAnother(in paths: GitListedPaths, budget: inout Int) -> Bool {
        if !own.contains(pattern), paths.contains(pattern) {
            return true
        }
        if let directory, paths.paths(startingWith: directory).contains(where: { !own.contains($0) }) {
            return true
        }
        return paths.globSelectsAnother(path, besides: own, budget: &budget) ?? true
    }

    /// Whether one of `globs` could select `path`: whether it has as many bytes as one of their paths or patterns,
    /// or lies under one of their directories. Its count comes first, and only a path whose bytes up to a `/` are
    /// as many as a directory's is copied, that far.
    static func paths(readBy globs: [GitGlobPathspec]) -> (String) -> Bool {
        // Whether a glob's path or pattern has as many bytes as each index.
        let longestCount = globs.map { max($0.path.count, $0.pattern.count) }.max() ?? 0
        var counts = [Bool](repeating: false, count: longestCount + 1)
        for glob in globs {
            counts[glob.path.count] = true
            counts[glob.pattern.count] = true
        }
        let directories = Set(globs.compactMap(\.directory))
        let lengths = Set(directories.map(\.count))
        let longest = lengths.max() ?? 0
        return { path in
            let bytes = path.utf8
            if bytes.count < counts.count, counts[bytes.count] {
                return true
            }
            guard longest > 0 else { return false }
            // A pattern is ASCII, so a directory named as one ends before a path's first byte outside it.
            var length = 0
            for byte in bytes {
                length += 1
                guard byte < 0x80, length <= longest else { return false }
                if byte == UInt8(ascii: "/"), lengths.contains(length),
                   directories.contains(Array(bytes.prefix(length)))
                {
                    return true
                }
            }
            return false
        }
    }
}
