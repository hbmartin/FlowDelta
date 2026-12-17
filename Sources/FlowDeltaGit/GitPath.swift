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

    /// A pathspec in ASCII that names `path`, a path outside ASCII, through `:(glob)` magic, so that it reaches git as
    /// it is: `:(glob)` and the path's `globPattern(_:)`.
    ///
    /// Git matches a glob by bytes, and its `?` matches any one byte but `/`, so the pathspec selects `path` and every
    /// other path that `globSelects(_:_:)` says it does. A glob with a wildcard selects no file under a directory its
    /// wildcards match, so it selects no file under a directory named `path`. But git first compares a pattern with a
    /// path as it would a literal pathspec, character for character, so the pathspec also selects a path that reads
    /// as the pattern does, and every file under a directory of that name: `:(glob)Caf??.swift` selects
    /// `Caf??.swift/Child.swift`, and `:(glob)a\*??.swift` selects `a\*??.swift`. `globDirectoryExclusion(_:)`
    /// leaves out that directory. Git reads the magic only when pathspecs are not literal, so the arguments need
    /// `--no-literal-pathspecs`.
    static func globPathspec(_ path: String) -> String {
        ":(glob)" + globPattern(path)
    }

    /// The pattern of `globPathspec(_:)` for `path`, after its magic: each byte outside ASCII becomes `?`, and `*`,
    /// `?`, `[` and `\` are escaped with a `\`. It is ASCII whatever `path` holds.
    static func globPattern(_ path: String) -> String {
        var pattern = ""
        for byte in path.utf8 {
            switch byte {
            case UInt8(ascii: "*"), UInt8(ascii: "?"), UInt8(ascii: "["), UInt8(ascii: "\\"):
                pattern += "\\" + String(UnicodeScalar(byte))
            case 0x80...:
                pattern += "?"
            default:
                pattern.unicodeScalars.append(UnicodeScalar(byte))
            }
        }
        return pattern
    }

    /// The pathspec that leaves out the files under a directory named as `globPattern(_:)` of `path` reads, which
    /// `globPathspec(_:)` of `path` also selects. Git reads it so whatever `GIT_LITERAL_PATHSPECS`,
    /// `GIT_GLOB_PATHSPECS` and `GIT_NOGLOB_PATHSPECS` hold, but only with `--no-literal-pathspecs`.
    static func globDirectoryExclusion(_ path: String) -> String {
        ":(exclude,literal)\(globPattern(path))/"
    }

    /// The pathspecs of `globDirectoryExclusion(_:)` for each of `paths` outside ASCII, but for one whose directory
    /// holds one of `paths`, which the exclusion would leave out too, as `globDirectoryHolds(_:oneOf:)` finds it.
    static func globDirectoryExclusions(_ paths: [String]) -> [String] {
        paths.filter { !isASCII($0) && !globDirectoryHolds($0, oneOf: paths) }.map(globDirectoryExclusion)
    }

    /// Whether the directory named as `globPattern(_:)` of `path` reads holds one of `paths`, by their bytes.
    static func globDirectoryHolds(_ path: String, oneOf paths: [String]) -> Bool {
        let directory = globPattern(path) + "/"
        return paths.contains { hasPrefix($0, directory) }
    }

    /// Whether the wildcards of `globPathspec(_:)` of `path` select `other`: they have as many bytes, and `other` has
    /// the byte of `path` wherever `path` is ASCII, and a byte other than `/` wherever it is not.
    static func globSelects(_ path: String, _ other: String) -> Bool {
        globSelects(Array(path.utf8), Array(other.utf8))
    }

    /// `globSelects(_:_:)` for the bytes of `path` and those of `other`, read where they lie.
    static func globSelects(_ path: [UInt8], _ other: UnsafeBufferPointer<UInt8>) -> Bool {
        path.count == other.count && zip(path, other).allSatisfy { own, byte in
            own < 0x80 ? own == byte : byte != UInt8(ascii: "/")
        }
    }

    /// `globSelects(_:_:)` for the bytes of two paths, from their byte at `start`, the bytes before which agree.
    static func globSelects(_ path: [UInt8], _ other: [UInt8], from start: Int = 0) -> Bool {
        guard path.count == other.count else { return false }
        var index = start
        while index < path.count {
            let (own, byte) = (path[index], other[index])
            guard own < 0x80 ? own == byte : byte != UInt8(ascii: "/") else { return false }
            index += 1
        }
        return true
    }
}
