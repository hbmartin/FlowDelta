import FlowDeltaCore
import Foundation

/// One changed path from `git diff --raw -z --no-abbrev`, or an untracked file.
struct GitRawChange: Equatable, Sendable {
    /// The mode Git records for a submodule commit.
    static let gitlinkMode = "160000"
    /// The mode Git records for a symbolic link.
    static let symbolicLinkMode = "120000"

    let oldMode: String
    let newMode: String
    let oldObjectID: String
    let newObjectID: String
    let oldPath: String?
    let newPath: String?
    /// Whether the file is untracked, so no Git diff covers it.
    var isUntracked = false

    /// Whether either side is a submodule commit rather than a file.
    var isGitlink: Bool {
        oldMode == Self.gitlinkMode || newMode == Self.gitlinkMode
    }

    /// The old path when its language is supported.
    var supportedOld: (path: String, language: SourceLanguage)? {
        oldPath.flatMap { path in SourceLanguage(path: path).map { (path, $0) } }
    }

    /// The new path when its language is supported.
    var supportedNew: (path: String, language: SourceLanguage)? {
        newPath.flatMap { path in SourceLanguage(path: path).map { (path, $0) } }
    }

    /// The distinct paths that select this change in `git diff`, sorted.
    var pathArguments: [String] {
        Array(Set([oldPath, newPath].compactMap(\.self))).sorted()
    }

    /// The path that names this change in messages.
    var displayPath: String {
        newPath ?? oldPath ?? "file"
    }

    /// An untracked file, which has no old side.
    static func untracked(_ path: String) -> GitRawChange {
        let missing = String(repeating: "0", count: 40)
        return GitRawChange(
            oldMode: "000000",
            newMode: "100644",
            oldObjectID: missing,
            newObjectID: missing,
            oldPath: nil,
            newPath: path,
            isUntracked: true
        )
    }
}

/// Reads the change list git prints for `diff --raw -z --no-abbrev`.
enum GitRawDiff {
    /// The options that make `git diff` print the change list this type reads.
    static let options = ["--raw", "-z", "--no-abbrev", "--find-renames", "--diff-filter=ACDMR"]

    /// Parses records of the form `:<old mode> <new mode> <old object> <new object> <status>`, each followed by its
    /// path, or by the old and new paths for a rename or copy.
    static func parse(_ data: Data) throws -> [GitRawChange] {
        let fields = data.split(separator: 0, omittingEmptySubsequences: true)
        var index = 0
        var changes: [GitRawChange] = []
        while index < fields.count {
            let header = try decode(fields[index]).split(separator: " ", omittingEmptySubsequences: false)
            guard header.count == 5, header[0].first == ":", let status = header[4].first else {
                throw GitRevisionProviderError.malformedNameStatus
            }
            let pathCount = status == "R" || status == "C" ? 2 : 1
            guard index + pathCount < fields.count else { throw GitRevisionProviderError.malformedNameStatus }
            let first = try decode(fields[index + 1])
            let second = pathCount == 2 ? try decode(fields[index + 2]) : first
            let (oldPath, newPath): (String?, String?) = switch status {
            case "A": (nil, first)
            case "D": (first, nil)
            case "M", "R", "C": (first, second)
            default: throw GitRevisionProviderError.malformedNameStatus
            }
            changes.append(GitRawChange(
                oldMode: String(header[0].dropFirst()),
                newMode: String(header[1]),
                oldObjectID: String(header[2]),
                newObjectID: String(header[3]),
                oldPath: oldPath,
                newPath: newPath
            ))
            index += 1 + pathCount
        }
        return changes
    }

    /// Parses the NUL-separated paths `git ls-files -z` prints.
    static func parsePaths(_ data: Data) throws -> [String] {
        try data.split(separator: 0, omittingEmptySubsequences: true).map(decode)
    }

    private static func decode(_ field: Data) throws -> String {
        guard let value = String(data: field, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: "name status")
        }
        return value
    }
}
