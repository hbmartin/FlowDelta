import Foundation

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
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDelta-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = GitIndexCopy(directory: directory, file: directory.appendingPathComponent("index"))
        do {
            try copy.fill(from: original.resolvingSymlinksInPath())
        } catch {
            copy.remove()
            throw error
        }
        return copy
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
        // A whole second, less one, is early enough however the date's fraction rounds. Git checks no entry against
        // an index dated zero, so the copy is dated a second later at the earliest.
        let seconds = max(1, (modified?.timeIntervalSince1970 ?? 0).rounded(.down) - 1)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path)
    }
}
