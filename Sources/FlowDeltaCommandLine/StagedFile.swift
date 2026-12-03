import FlowDeltaFileAccess
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Keeps a fully written report in a private directory on the destination volume until it can be installed.
final class StagedFile {
    private static let stagedName = "report"
    private let path: String
    private let destination: String
    private let temporary: String
    private let parent: Int32
    private let staging: Int32
    private let original: FileVersion?

    init(_ data: Data, replacing url: URL, path: String) throws {
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw Self.failure(path, errno) }
        let temporary = ".flowdelta-\(UUID().uuidString)"
        var staging: Int32 = -1
        var created = false
        var finished = false
        defer {
            if !finished {
                Self.clean(parent: parent, staging: staging, temporary: created ? temporary : nil)
            }
        }
        let destination = url.lastPathComponent
        let original = try Self.version(in: parent, name: destination, path: path)
        guard mkdirat(parent, temporary, 0o700) == 0 else { throw Self.failure(path, errno) }
        created = true
        staging = openat(parent, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard staging >= 0 else { throw Self.failure(path, errno) }
        try Self.check(flowdelta_clear_access_acl(staging), path: path)
        guard fchmod(staging, 0o700) == 0 else { throw Self.failure(path, errno) }

        let file = openat(staging, Self.stagedName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.failure(path, errno) }
        do {
            try Self.check(flowdelta_clear_access_acl(file), path: path)
            guard fchmod(file, 0o600) == 0 else { throw Self.failure(path, errno) }
            try FileDescriptorWriter.write(data, to: file)
        } catch {
            close(file)
            if case let OutputWriterError.writeFailed(code) = error {
                throw Self.failure(path, code)
            }
            throw error
        }
        guard close(file) == 0 else { throw Self.failure(path, errno) }

        self.path = path
        self.destination = destination
        self.temporary = temporary
        self.parent = parent
        self.staging = staging
        self.original = original
        finished = true
    }

    deinit {
        Self.clean(parent: parent, staging: staging, temporary: temporary)
    }

    /// Finish any fallible metadata work while all outputs are still private.
    func prepareAccess() throws {
        guard let original else { return }
        try checkDestination()
        try preserveAccess(from: original)
    }

    func commit() throws {
        guard original != nil else {
            // A new destination must still be absent when the report is installed.
            try Self.check(flowdelta_install_new_file(staging, Self.stagedName, parent, destination), path: path)
            return
        }
        try checkDestination()
        guard renameat(staging, Self.stagedName, parent, destination) == 0 else {
            throw Self.failure(path, errno)
        }
    }

    private func checkDestination() throws {
        guard try Self.version(in: parent, name: destination, path: path) == original else {
            throw OutputWriterError.fileWriteFailed(path: path, reason: "The destination changed while staging output.")
        }
    }

    private func preserveAccess(from version: FileVersion) throws {
        let flags = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let readable = openat(parent, destination, O_RDONLY | flags)
        let source = readable >= 0 || errno != EACCES ? readable : openat(parent, destination, O_WRONLY | flags)
        guard source >= 0 else { throw Self.failure(path, errno) }
        defer { close(source) }
        let target = openat(staging, Self.stagedName, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard target >= 0 else { throw Self.failure(path, errno) }
        defer { close(target) }

        var info = stat()
        guard fstat(source, &info) == 0 else { throw Self.failure(path, errno) }
        guard FileVersion(info) == version else {
            throw OutputWriterError.fileWriteFailed(path: path, reason: "The destination changed while staging output.")
        }
        guard fstat(target, &info) == 0 else { throw Self.failure(path, errno) }
        if info.st_uid != version.owner || info.st_gid != version.group {
            guard fchown(target, version.owner, version.group) == 0 else { throw Self.failure(path, errno) }
        }
        guard fchmod(target, version.mode & 0o777) == 0 else { throw Self.failure(path, errno) }
        try Self.check(flowdelta_copy_access_acl(source, target), path: path)
    }

    private static func version(in directory: Int32, name: String, path: String) throws -> FileVersion? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT {
                return nil
            }
            throw failure(path, code)
        }
        guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
            throw OutputWriterError.fileWriteFailed(path: path, reason: "The destination is no longer a regular file.")
        }
        return FileVersion(info)
    }

    private static func check(_ code: Int32, path: String) throws {
        guard code == 0 else { throw failure(path, code) }
    }

    private static func failure(_ path: String, _ code: Int32) -> OutputWriterError {
        .fileWriteFailed(path: path, reason: FileSystem.message(for: code))
    }

    private static func clean(parent: Int32, staging: Int32, temporary: String?) {
        if staging >= 0 {
            unlinkat(staging, stagedName, 0)
            close(staging)
        }
        if let temporary {
            unlinkat(parent, temporary, AT_REMOVEDIR)
        }
        close(parent)
    }
}

private struct FileVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let owner: uid_t
    let group: gid_t
    private let size: off_t
    private let changedSecond: Int
    private let changedNanosecond: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        owner = info.st_uid
        group = info.st_gid
        size = info.st_size
        #if canImport(Darwin)
            let changed = info.st_ctimespec
        #else
            let changed = info.st_ctim
        #endif
        changedSecond = Int(changed.tv_sec)
        changedNanosecond = Int(changed.tv_nsec)
    }
}
