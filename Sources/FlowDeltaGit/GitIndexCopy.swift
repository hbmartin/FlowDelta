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
/// index the copy names could go between two of its reads. The copy is flattened as it is taken instead: asked of the
/// original, `git rev-parse --shared-index-path` names its shared index, which is linked beside the copy by that name,
/// so that no directory need be listed, and asked of the copy, it must name the same one, which the copied bytes
/// name. That shared index is copied beside the copy, from the git directory or from beside the original,
/// `git update-index --no-split-index` writes the copy whole, and the shared copy is removed. Writing the copy, git
/// zeroes the recorded size of each entry whose file changed with the same size and time, as it does in any index it
/// writes, so the file still reads as changed, and the copy is then dated before the original again. Another process
/// that stages files can change the original's shared index after the index is copied, or remove it before it is
/// read, so the copy is then taken again, up to `maximumAttempts` times in all. A sparse index, which a sparse
/// checkout with `index.sparse` writes, is never split, and its copy is kept as it is.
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

    /// How many times `capture` takes the copy, each time the shared index it named could not be read, or was not the
    /// original's.
    static let maximumAttempts = 3

    /// Copies the index of the repository at `topLevel` into a new temporary directory, flattened when it is split,
    /// and holds the copy's lock.
    ///
    /// - Throws: `GitIndexCopyError` when the shared index of each of `maximumAttempts` copies could not be read.
    static func capture(runner: GitCommandRunner, topLevel: URL) async throws -> GitIndexCopy {
        let original = try await path(
            from: runner.run(["rev-parse", "--git-path", "index"], in: topLevel)
        ).map { Self.url($0, in: topLevel) }
        var attempt = 1
        while true {
            do {
                return try await capture(original: original, runner: runner, topLevel: topLevel)
            } catch let error as SharedIndexUnreadable {
                guard attempt < maximumAttempts else {
                    throw GitIndexCopyError(attempts: attempt, reason: error.reason)
                }
                attempt += 1
            }
        }
    }

    /// Copies the index at `original`, when there is one, into a new temporary directory, flattens the copy when it
    /// is split, and takes its lock. Throws `SharedIndexUnreadable` when the copy's shared index could not be read.
    private static func capture(original: URL?, runner: GitCommandRunner, topLevel: URL) async throws -> GitIndexCopy {
        let directory = try privateDirectory()
        let copy = GitIndexCopy(directory: directory, file: directory.appendingPathComponent("index"))
        do {
            if let original, let date = try copy.fill(from: original.resolvingSymlinksInPath()) {
                if let shared = try await copy.sharedIndex(of: original, runner: runner, topLevel: topLevel) {
                    try await copy.flatten(sharedIndex: shared, runner: runner, topLevel: topLevel)
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o600, .modificationDate: date],
                        ofItemAtPath: copy.file.path
                    )
                }
                copy.removeSharedIndexes()
            }
            try copy.lock()
        } catch {
            copy.remove()
            throw error
        }
        return copy
    }

    /// The one path `rev-parse` printed in `output`, or nil when it printed none. Git prints a path as it is, a
    /// newline in it too, and ends it with a newline of its own, so only that last newline is removed.
    private static func path(from output: Data) throws -> String? {
        var output = output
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

    /// The name of the shared index the copy names, with the places git looks for it: the git directory, then beside
    /// the index at `original`. Nil when the copy is not split.
    ///
    /// Git reads the shared index of the index it reads from the git directory or, from git 2.34, from beside that
    /// index, so the one the original names is linked beside the copy first, by its name: the directory that holds
    /// the original may be searched without being listed. The copy must then name the same one. When it names
    /// another, as when another process staged files after the index was copied, or git cannot read the one either
    /// names, as when it is gone, this throws `SharedIndexUnreadable`.
    private func sharedIndex(
        of original: URL,
        runner: GitCommandRunner,
        topLevel: URL
    ) async throws -> (name: String, places: [URL])? {
        let beside = original.deletingLastPathComponent()
        let originalName = try await Self.sharedIndexPath(of: original, runner: runner, topLevel: topLevel)?
            .lastPathComponent
        if let originalName {
            // A shared index that cannot be linked is left to the git directory.
            try? FileManager.default.createSymbolicLink(
                at: directory.appendingPathComponent(originalName),
                withDestinationURL: beside.appendingPathComponent(originalName)
            )
        }
        let named = try await Self.sharedIndexPath(of: file, runner: runner, topLevel: topLevel)
        guard named?.lastPathComponent == originalName else {
            throw SharedIndexUnreadable(
                reason: "The index names \(originalName ?? "no shared index"), but its copy names "
                    + "\(named?.lastPathComponent ?? "none")."
            )
        }
        guard let named else { return nil }
        return (named.lastPathComponent, [named, beside.appendingPathComponent(named.lastPathComponent)])
    }

    /// The shared index the index at `index` names, as `git rev-parse --shared-index-path` prints it, or nil when
    /// the index is not split.
    ///
    /// With `core.splitIndex` on, git names the shared index of a split index whatever the repository configures, and
    /// one of all zeros for an index that is not split. It reads that shared index to answer, so this throws
    /// `SharedIndexUnreadable` when git cannot read it, as when it is gone.
    ///
    /// Git never splits a sparse index, which `index.sparse` writes in a sparse checkout of cone mode, and with
    /// `core.splitIndex` on it refuses to read one: it exits with status 128 and says
    /// `cannot use split index with a sparse index`, in English, since the runner sets `LC_ALL=C`. That refusal says
    /// the index is not split, and its copy is kept as it is. Git is asked rather than the index's own `sdir`
    /// extension read, since only a walk of every entry before it finds it, in any of the index's versions and with
    /// either hash's length. A git that worded the refusal otherwise would fail the comparison after its attempts,
    /// naming the refusal, rather than misread the index.
    private static func sharedIndexPath(of index: URL, runner: GitCommandRunner, topLevel: URL) async throws -> URL? {
        var probing = runner
        probing.indexFile = index
        let arguments = ["-c", "core.splitIndex=true", "rev-parse", "--shared-index-path"]
        let result = try await probing.execute(arguments, in: topLevel)
        if result.status == 128, result.errorMessage.contains("cannot use split index with a sparse index") {
            return nil
        }
        guard result.status == 0 else {
            throw SharedIndexUnreadable(reason: GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: result.errorMessage
            ).description)
        }
        guard let path = try Self.path(from: result.output) else { return nil }
        let named = Self.url(path, in: topLevel)
        let name = named.lastPathComponent
        let prefix = "sharedindex."
        guard name.hasPrefix(prefix), name.dropFirst(prefix.count).contains(where: { $0 != "0" }) else { return nil }
        return named
    }

    /// Removes the shared indexes and their links beside the copy.
    private func removeSharedIndexes() {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
            where name.hasPrefix("sharedindex.")
        {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Writes the copy whole, so that it no longer names its shared index. The shared index is copied beside it
    /// first, in place of its link, from the first of its places that holds it, where git looks once the git
    /// directory no longer does. Throws `SharedIndexUnreadable` when no place holds it any longer, or git cannot
    /// write the copy.
    private func flatten(
        sharedIndex: (name: String, places: [URL]),
        runner: GitCommandRunner,
        topLevel: URL
    ) async throws {
        let manager = FileManager.default
        let shared = directory.appendingPathComponent(sharedIndex.name)
        try? manager.removeItem(at: shared)
        guard let place = sharedIndex.places.first(where: { manager.fileExists(atPath: $0.path) }) else {
            throw SharedIndexUnreadable(reason: "\(sharedIndex.name) is gone.")
        }
        do {
            try manager.copyItem(at: place, to: shared)
        } catch {
            throw SharedIndexUnreadable(
                reason: "\(sharedIndex.name) could not be copied: \(error.localizedDescription)"
            )
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: shared.path)
        var flattening = runner
        flattening.indexFile = file
        // `core.splitIndex=false` keeps git from warning that the repository configures a split index.
        let arguments = ["-c", "core.splitIndex=false", "update-index", "--no-split-index"]
        let result = try await flattening.execute(arguments, in: topLevel)
        guard result.status == 0 else {
            throw SharedIndexUnreadable(reason: GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: result.errorMessage
            ).description)
        }
    }

    /// Takes the copy's lock file, which git creates to rewrite an index and finds taken, so it leaves the copy as
    /// it is.
    private func lock() throws {
        let lock = directory.appendingPathComponent(file.lastPathComponent + ".lock")
        try Data().write(to: lock, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
    }
}

/// Why one copy of the index could not be flattened: the shared index it named could not be read.
private struct SharedIndexUnreadable: Error {
    let reason: String
}

/// The index could not be copied: each time, the shared index of the copy's split index could not be read, as when
/// other git processes stage files meanwhile and remove the shared index the copy named.
struct GitIndexCopyError: Error, Sendable, CustomStringConvertible {
    let attempts: Int
    /// Why the last copy failed.
    let reason: String

    var description: String {
        "Could not copy the index in \(attempts) attempts: each time, its shared index could not be read, as when "
            + "another git process stages files meanwhile. Try again once it is done. Last failure: \(reason)"
    }
}
