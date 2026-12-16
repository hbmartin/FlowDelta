import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// A copy of the repository's index, which every git command of one comparison reads in place of the index itself.
///
/// A comparison with the index, or with the working tree, whose tracked files the index lists, reads the index many
/// times: `git diff --raw` lists the changes and their blobs, which the snapshots read, and a `git diff` for each file
/// makes its patch. Another process can stage or unstage files between those reads, and a patch would then describe
/// another version than its snapshots, or none. Taken once, before the changes are listed, the copy holds every read
/// to the files staged then. The working tree's files are still read as they are on disk.
///
/// The copy is taken from the index file `git rev-parse --git-path index` names, which follows a linked worktree to
/// its own index, and `GIT_INDEX_FILE` when the environment sets it. A split index still finds its shared index in
/// the git directory. A repository without an index file gets no copy either, which git reads as an empty index, as
/// it does the missing original.
///
/// Git trusts an index entry whose file on disk has the size and modification time it recorded, unless the file was
/// modified no earlier than the index was written: then its contents are compared. The copy is given a modification
/// time a second or two before the original's, so git compares the contents of every file it would have compared,
/// and a few more.
///
/// The copy holds the repository's paths, the object IDs staged for them and their files' metadata, so only its
/// user may read it, even in a temporary directory other users share: the directory is created at once with mode
/// 0700, and the copy has mode 0600.
struct GitIndexCopy: Sendable {
    /// The temporary directory that holds the copy.
    let directory: URL
    /// The copy, which git reads through `GIT_INDEX_FILE`.
    let file: URL

    /// Copies the index of the repository at `topLevel` into a new temporary directory.
    static func capture(runner: GitCommandRunner, topLevel: URL) async throws -> GitIndexCopy {
        var path = try await runner.string(["rev-parse", "--git-path", "index"], in: topLevel, context: "index path")
        if path.hasSuffix("\n") {
            path.removeLast()
        }
        let original = path.hasPrefix("/")
            ? URL(fileURLWithPath: path, isDirectory: false)
            : topLevel.appendingPathComponent(path, isDirectory: false)
        let directory = try privateDirectory()
        let copy = GitIndexCopy(directory: directory, file: directory.appendingPathComponent("index"))
        do {
            try copy.fill(from: original.resolvingSymlinksInPath())
        } catch {
            copy.remove()
            throw error
        }
        return copy
    }

    /// Creates a new directory in the temporary directory that only this user may enter, with `mkdtemp`, which makes
    /// it with mode 0700 under a name no other directory has.
    private static func privateDirectory() throws -> URL {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("FlowDelta-index-XXXXXX").path
        var bytes = Array(template.utf8CString)
        let path = bytes.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress).map { String(cString: $0) }
        }
        guard let path else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Removes the copy and its directory.
    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Copies `original`, when it exists, and dates the copy before it. The original's time is read first: git
    /// replaces the index by renaming a newer file over it, so the file copied is never older.
    private func fill(from original: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: original.path) else { return }
        let modified = try manager.attributesOfItem(atPath: original.path)[.modificationDate] as? Date
        try manager.copyItem(at: original, to: file)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // A whole second, less one, is early enough however the date's fraction rounds. Git checks no entry against
        // an index dated zero, so the copy is dated a second later at the earliest.
        let seconds = max(1, (modified?.timeIntervalSince1970 ?? 0).rounded(.down) - 1)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path)
    }
}
