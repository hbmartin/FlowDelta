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
