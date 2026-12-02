import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The file an output path names, and how it is written.
struct OutputTarget {
    enum Mode: Equatable {
        /// A missing or regular file, replaced by renaming a finished temporary file over it.
        case replace(URL)
        /// A device, FIFO or socket, or anything under `/dev` or `/proc`, opened and written where it is.
        case inPlace(URL)
    }

    /// The path as the command line gave it.
    let path: String
    let mode: Mode

    /// Whether the file is written where it is, as a FIFO is, so a reader on its other end can leave early.
    var writesInPlace: Bool {
        if case .inPlace = mode {
            return true
        }
        return false
    }

    /// The same for every path that names this file: symbolic links resolved, and case folded on a volume that
    /// ignores case.
    let identity: String

    /// Resolves `url`, which `path` names. A symbolic link is followed to the file it names, so writing replaces
    /// that file and keeps the link, even when the file does not exist yet.
    init(path: String, url: URL) throws {
        self.path = path
        let location = url.path
        guard !Self.isSpecialPath(location) else {
            mode = .inPlace(url)
            identity = FileSystem.realPath(location) ?? location
            return
        }
        switch FileSystem.kind(of: location, followingLinks: false) {
        case nil, .regular?:
            mode = .replace(url)
        case .symbolicLink?:
            mode = try Self.linkedMode(path: path, link: url)
        case .directory?:
            throw OutputWriterError.fileWriteFailed(path: path, reason: "It is a directory.")
        case .other?:
            mode = .inPlace(url)
        }
        switch mode {
        case let .replace(file):
            identity = Self.identity(ofReplaceable: file)
        case let .inPlace(file):
            identity = FileSystem.realPath(file.path) ?? file.path
        }
    }

    /// The mode for a symbolic link: replace the regular or missing file it ends at, or write a special file in
    /// place.
    private static func linkedMode(path: String, link: URL) throws -> Mode {
        switch FileSystem.kind(of: link.path, followingLinks: true) {
        case nil:
            return try .replace(danglingDestination(path: path, link: link))
        case .regular?:
            let resolved = FileSystem.realPath(link.path) ?? link.path
            let url = URL(fileURLWithPath: resolved)
            return isSpecialPath(resolved) ? .inPlace(url) : .replace(url)
        case .directory?:
            throw OutputWriterError.fileWriteFailed(path: path, reason: "It names a directory.")
        case .symbolicLink?, .other?:
            return .inPlace(link)
        }
    }

    /// The missing file a chain of symbolic links ends at.
    private static func danglingDestination(path: String, link: URL) throws -> URL {
        var current = link
        for _ in 0 ..< 40 {
            guard FileSystem.kind(of: current.path, followingLinks: false) == .symbolicLink else { return current }
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: current.path)
            current = URL(fileURLWithPath: destination, relativeTo: current.deletingLastPathComponent())
                .absoluteURL
                .standardizedFileURL
        }
        throw OutputWriterError.fileWriteFailed(path: path, reason: "Too many levels of symbolic links.")
    }

    /// The real path of `url`'s deepest existing directory followed by the components that do not exist yet, case
    /// folded when that directory's volume ignores case.
    private static func identity(ofReplaceable url: URL) -> String {
        var existing = url
        var missing: [String] = []
        while FileSystem.kind(of: existing.path, followingLinks: false) == nil, existing.path != "/" {
            missing.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        let base = FileSystem.realPath(existing.path) ?? existing.path
        let resolved = missing.reduce(URL(fileURLWithPath: base)) { $0.appendingPathComponent($1) }.path
        return FileSystem.isCaseSensitive(URL(fileURLWithPath: base)) ? resolved : resolved.lowercased()
    }

    /// Whether `path` lies in a device or process file system, where files cannot be replaced by renaming.
    private static func isSpecialPath(_ path: String) -> Bool {
        ["/dev", "/proc"].contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}

/// File system queries the output writer needs, through the C library so they read the same on every platform.
enum FileSystem {
    enum Kind: Equatable {
        case regular
        case directory
        case symbolicLink
        /// A device, FIFO or socket.
        case other
    }

    /// The kind of file at `path`, or nil when nothing is there (or, following links, a link leads nowhere).
    static func kind(of path: String, followingLinks: Bool) -> Kind? {
        var info = stat()
        guard (followingLinks ? stat(path, &info) : lstat(path, &info)) == 0 else { return nil }
        switch UInt32(info.st_mode) & UInt32(S_IFMT) {
        case UInt32(S_IFREG): return .regular
        case UInt32(S_IFDIR): return .directory
        case UInt32(S_IFLNK): return .symbolicLink
        default: return .other
        }
    }

    /// `path` with every symbolic link resolved, or nil when it does not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether the volume holding `directory` tells names apart by case. Linux volumes are assumed to.
    static func isCaseSensitive(_ directory: URL) -> Bool {
        #if canImport(Darwin)
            let values = try? directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            return values?.volumeSupportsCaseSensitiveNames ?? false
        #else
            return true
        #endif
    }
}
