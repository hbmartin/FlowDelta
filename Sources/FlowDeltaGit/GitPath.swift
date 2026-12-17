import Foundation

/// Compares repository paths as git does: by their bytes.
///
/// A Swift string compares by canonical equivalence and grapheme, so `é.swift` with its accent precomposed equals
/// `e\u{301}.swift` with it decomposed, and `Nest.swift/\u{301}Moved.swift`, whose accent joins the slash before it
/// into one character, does not start with `Nest.swift/`. To git the first two are two files, and the third lies in
/// the directory `Nest.swift`. These compare their UTF-8 bytes instead.
enum GitPath {
    /// Whether `path` and `other` are the same path, byte for byte.
    static func isSame(_ path: String, as other: String) -> Bool {
        path.utf8.elementsEqual(other.utf8)
    }

    /// Whether `path` starts with the bytes of `prefix`.
    static func hasPrefix(_ path: String, _ prefix: String) -> Bool {
        path.utf8.starts(with: prefix.utf8)
    }

    /// Whether every byte of `path` is ASCII, so that it can reach git as an argument as it is. Foundation on macOS
    /// passes each argument with its accents decomposed, so a path outside ASCII could name another file, or none,
    /// whatever the repository's `core.precomposeUnicode`, and elsewhere git reads it as it is.
    static func isASCII(_ path: String) -> Bool {
        path.utf8.allSatisfy { $0 < 0x80 }
    }

    /// The distinct paths of `paths`, byte for byte, in the order of their bytes.
    static func distinctSorted(_ paths: some Sequence<String>) -> [String] {
        var seen = Set<[UInt8]>()
        return paths.filter { seen.insert(Array($0.utf8)).inserted }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}
