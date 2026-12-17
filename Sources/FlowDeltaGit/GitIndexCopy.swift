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
/// its own index, and `GIT_INDEX_FILE` when the environment sets it. A repository without an index file gets no copy
/// either, which git reads as an empty index, as it does the missing original.
///
/// Git trusts an index entry whose file on disk has the size and modification time it recorded, unless the file was
/// modified no earlier than the index was written: then its contents are compared. The copy is given a modification
/// time a second or two before the original's, so git compares the contents of every file it would have compared,
/// and a few more.
///
/// A split index, which `core.splitIndex` or `git update-index --split-index` makes, holds only the entries changed
/// since its shared index, `sharedindex.<hash>`, which git looks for in the git directory and, from git 2.34, beside
/// the index. Whenever git writes a new shared index, it removes the others that no index has read or written for
/// `splitIndex.sharedIndexExpire`, two weeks by default, and every one of them when that is `now`, so the shared
/// index the copy names could go between two of its reads. The copy is flattened as it is taken instead: the shared
/// index `git rev-parse --shared-index-path` names is copied beside it, from the git directory or from beside the
/// original, `git update-index --no-split-index` writes the copy whole, and the shared copy is removed. Writing the
/// copy, git zeroes the recorded size of each entry whose file changed with the same size and time, as it does in
/// any index it writes, so the file still reads as changed, and the copy is then dated before the original again.
///
/// `git diff` rewrites an index it reads, to refresh the entries of files whose metadata changed and whose contents
/// did not, and with `core.splitIndex` it would split the copy again into a new shared index in the git directory,
/// removing the expired ones there, the repository's own among them. It refreshes an index only when it can take
/// the index's lock file, `index.lock`, and otherwise leaves the index as it is, so the copy's lock is held until the
/// copy is removed, and every read finds the copy as it was taken.
///
/// The copy holds the repository's paths, the object IDs staged for them and their files' metadata, so only its
/// user may read it, even in a temporary directory other users share: the directory is created at once with mode
/// 0700, and the copy has mode 0600.
struct GitIndexCopy: Sendable {
    /// The temporary directory that holds the copy.
    let directory: URL
    /// The copy, which git reads through `GIT_INDEX_FILE`.
    let file: URL

    /// Copies the index of the repository at `topLevel` into a new temporary directory, flattened when it is split,
    /// and holds the copy's lock.
    static func capture(runner: GitCommandRunner, topLevel: URL) async throws -> GitIndexCopy {
        let original = try await path(["rev-parse", "--git-path", "index"], runner: runner, topLevel: topLevel)
            .map { Self.url($0, in: topLevel) }
        // With `core.splitIndex` on, git names the shared index of a split index whatever the repository configures,
        // and one of all zeros for an index that is not split. The shared index is named before the index is
        // copied: an index written meanwhile names the shared index git wrote with it, which is the newest, so git
        // keeps it when it next removes the expired ones.
        let sharedPath = try await path(
            ["-c", "core.splitIndex=true", "rev-parse", "--shared-index-path"],
            runner: runner,
            topLevel: topLevel
        )
        let directory = try privateDirectory()
        let copy = GitIndexCopy(directory: directory, file: directory.appendingPathComponent("index"))
        do {
            if let original, let date = try copy.fill(from: original.resolvingSymlinksInPath()),
               let sharedPath, let shared = Self.sharedIndex(sharedPath, of: original, in: topLevel)
            {
                try await copy.flatten(sharedIndex: shared, runner: runner, topLevel: topLevel)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600, .modificationDate: date],
                    ofItemAtPath: copy.file.path
                )
            }
            try copy.lock()
        } catch {
            copy.remove()
            throw error
        }
        return copy
    }

    /// The one path `rev-parse` prints for `arguments`, or nil when it prints none. Git prints a path as it is, a
    /// newline in it too, and ends it with a newline of its own, so only that last newline is removed.
    private static func path(_ arguments: [String], runner: GitCommandRunner, topLevel: URL) async throws -> String? {
        var output = try await runner.run(arguments, in: topLevel)
        if output.last == UInt8(ascii: "\n") {
            output.removeLast()
        }
        return output.isEmpty ? nil : try GitCommandRunner.decode(output, context: "index path")
    }

    /// The file `path` names, relative to `topLevel` unless it is absolute.
    private static func url(_ path: String, in topLevel: URL) -> URL {
        path.hasPrefix("/")
            ? URL(fileURLWithPath: path, isDirectory: false)
            : topLevel.appendingPathComponent(path, isDirectory: false)
    }

    /// The name of the shared index `path` names in the git directory, with the places git looks for it: the git
    /// directory, then beside the index at `original`. Nil when `path` names none, or the all-zero one of an index
    /// that is not split.
    private static func sharedIndex(
        _ path: String,
        of original: URL,
        in topLevel: URL
    ) -> (name: String, places: [URL])? {
        let named = url(path, in: topLevel)
        let name = named.lastPathComponent
        let prefix = "sharedindex."
        guard name.hasPrefix(prefix), name.dropFirst(prefix.count).contains(where: { $0 != "0" }) else { return nil }
        return (name, [named, original.deletingLastPathComponent().appendingPathComponent(name)])
    }

    /// Creates a new directory in the temporary directory that only this user may enter, with `mkdtemp`, which makes
    /// it with mode 0700 under a name no other directory has.
    private static func privateDirectory() throws -> URL {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("FlowDelta-index-XXXXXX").path
        var bytes = Array(template.utf8CString)
        let path = bytes.withUnsafeMutableBufferPointer { buffer -> String? in
            // Glibc declares `mkdtemp`'s template as a pointer that cannot be nil, where Darwin's may be.
            guard let start = buffer.baseAddress, let made = mkdtemp(start) else { return nil }
            return String(cString: made)
        }
        guard let path else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Removes the copy and its directory.
    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Copies `original`, when it exists, and dates the copy before it, returning that date. The original's time is
    /// read first: git replaces the index by renaming a newer file over it, so the file copied is never older.
    private func fill(from original: URL) throws -> Date? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: original.path) else { return nil }
        let modified = try manager.attributesOfItem(atPath: original.path)[.modificationDate] as? Date
        try manager.copyItem(at: original, to: file)
        // A whole second, less one, is early enough however the date's fraction rounds. Git checks no entry against
        // an index dated zero, so the copy is dated a second later at the earliest.
        let date = Date(timeIntervalSince1970: max(1, (modified?.timeIntervalSince1970 ?? 0).rounded(.down) - 1))
        try manager.setAttributes([.posixPermissions: 0o600, .modificationDate: date], ofItemAtPath: file.path)
        return date
    }

    /// Writes the copy whole, so that it no longer names its shared index. The shared index is copied beside it
    /// first, from the first of its places that holds it, where git looks once the git directory no longer does.
    private func flatten(
        sharedIndex: (name: String, places: [URL]),
        runner: GitCommandRunner,
        topLevel: URL
    ) async throws {
        let manager = FileManager.default
        let shared = directory.appendingPathComponent(sharedIndex.name)
        if let place = sharedIndex.places.first(where: { manager.fileExists(atPath: $0.path) }) {
            try manager.copyItem(at: place, to: shared)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: shared.path)
        }
        var flattening = runner
        flattening.indexFile = file
        // `core.splitIndex=false` keeps git from warning that the repository configures a split index.
        _ = try await flattening.run(
            ["-c", "core.splitIndex=false", "update-index", "--no-split-index"],
            in: topLevel
        )
        try? manager.removeItem(at: shared)
    }

    /// Takes the copy's lock file, which git creates to rewrite an index and finds taken, so it leaves the copy as
    /// it is.
    private func lock() throws {
        let lock = directory.appendingPathComponent(file.lastPathComponent + ".lock")
        try Data().write(to: lock, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
    }
}
