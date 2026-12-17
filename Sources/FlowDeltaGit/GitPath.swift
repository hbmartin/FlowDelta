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
    /// it is: each byte outside ASCII becomes `?`, and `*`, `?`, `[` and `\` are escaped with a `\`.
    ///
    /// Git matches a glob by bytes, and its `?` matches any one byte but `/`, so the pathspec selects `path` and every
    /// other path that `globSelects(_:_:)` says it does. Unlike a literal pathspec, a glob with a wildcard never
    /// selects the files under a directory it matches, so it selects no file under a directory named `path` either.
    /// Git reads the magic only when pathspecs are not literal, so the arguments need `--no-literal-pathspecs`.
    static func globPathspec(_ path: String) -> String {
        var pattern = ":(glob)"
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

    /// Whether `globPathspec(_:)` of `path` selects `other`: they have as many bytes, and `other` has the byte of
    /// `path` wherever `path` is ASCII, and a byte other than `/` wherever it is not.
    static func globSelects(_ path: String, _ other: String) -> Bool {
        path.utf8.count == other.utf8.count && zip(path.utf8, other.utf8).allSatisfy { own, byte in
            own < 0x80 ? own == byte : byte != UInt8(ascii: "/")
        }
    }
}
