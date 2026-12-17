/// A repository path compared by its bytes, as git compares paths.
///
/// A Swift string compares by canonical equivalence, so `caf\u{e9}/a.go`, with its accent precomposed, equals
/// `cafe\u{301}/a.go`, with it decomposed. To git they are two files in two folders. As keys of a map or members of a
/// set, two of these stay two.
package struct ExactPath: Hashable, Sendable {
    package let path: String

    package init(_ path: String) {
        self.path = path
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        isSame(lhs.path, as: rhs.path)
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(path.utf8.count)
        for byte in path.utf8 {
            hasher.combine(byte)
        }
    }

    /// Whether `path` and `other` are the same path, byte for byte.
    package static func isSame(_ path: String, as other: String) -> Bool {
        path.utf8.elementsEqual(other.utf8)
    }
}

extension ExactPath: Comparable {
    /// Paths sort as strings do, and two spellings of one string sort by their bytes, as `precedes(_:_:)` orders them.
    package static func < (lhs: Self, rhs: Self) -> Bool {
        precedes(lhs.path, rhs.path)
    }

    /// Whether `path` sorts before `other`: as strings do, and for two spellings of one string, such as a precomposed
    /// and a decomposed accent, by their bytes. Paths that differ as strings keep the order they have always had, and
    /// two files whose paths differ only in how an accent is composed still come in one order whatever order they
    /// came in.
    package static func precedes(_ path: String, _ other: String) -> Bool {
        if path != other {
            return path < other
        }
        return path.utf8.lexicographicallyPrecedes(other.utf8)
    }
}
