import Foundation

/// Extracts downloaded archives, which are untrusted data, with the system `tar`.
///
/// Before extracting, it lists the archive and refuses absolute member names, `..` components, links, devices and
/// any warning `tar` prints while listing. It extracts into a directory that must not exist yet, without restoring
/// owners, and afterwards refuses any link or special file that appeared anyway. Nothing extracted is ever run.
public struct ArchiveExtractor: Sendable {
    public let tar: URL

    public init(tar: URL) {
        self.tar = tar
    }

    /// An extractor that uses the first `tar` on `PATH`.
    public static func system() throws -> ArchiveExtractor {
        guard let tar = ProcessRunner.locate("tar") else {
            throw FetchError.toolNotFound("tar")
        }
        return ArchiveExtractor(tar: tar)
    }

    /// Extracts the gzip-compressed tar archive at `archive` into `destination`, which must not exist. On failure
    /// `destination` is removed.
    public func extractTarGzip(_ archive: URL, into destination: URL) throws {
        try validateListing(of: archive)
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else {
            throw FetchError.unsafeArchive("\(destination.path) already exists; extraction needs a fresh directory")
        }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        do {
            let result = try ProcessRunner.run(
                tar,
                ["-x", "-z", "-f", archive.path, "-C", destination.path, "--no-same-owner"]
            )
            guard result.status == 0 else {
                throw FetchError.toolFailed(tool: "tar", status: result.status, message: result.standardErrorText)
            }
            try Self.checkTree(at: destination)
        } catch {
            try? manager.removeItem(at: destination)
            throw error
        }
    }

    /// Refuses an archive whose listing names a member outside the destination, a link or a special file.
    func validateListing(of archive: URL) throws {
        let names = try list(archive, verbose: false)
        let details = try list(archive, verbose: true)
        guard names.count == details.count else {
            throw FetchError.unsafeArchive("member names do not list one per line")
        }
        for (name, detail) in zip(names, details) {
            if name.isEmpty || name.hasPrefix("/") || name.split(separator: "/").contains("..") {
                throw FetchError.unsafeArchive("member '\(name)' would extract outside the destination")
            }
            guard let type = detail.first, type == "-" || type == "d" else {
                throw FetchError.unsafeArchive("member '\(name)' is a link or special file")
            }
        }
    }

    private func list(_ archive: URL, verbose: Bool) throws -> [String] {
        let flags = verbose ? ["-t", "-v", "-z", "-f"] : ["-t", "-z", "-f"]
        let result = try ProcessRunner.run(tar, flags + [archive.path])
        guard result.status == 0 else {
            throw FetchError.toolFailed(tool: "tar", status: result.status, message: result.standardErrorText)
        }
        let warnings = result.standardErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard warnings.isEmpty else {
            throw FetchError.unsafeArchive("tar warned while listing the archive: \(warnings)")
        }
        return result.standardOutputText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Refuses any symbolic link, hard link or special file under `root`.
    static func checkTree(at root: URL) throws {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(atPath: root.path) else {
            throw FetchError.unsafeArchive("cannot list \(root.path)")
        }
        while let relative = enumerator.nextObject() as? String {
            let path = root.appendingPathComponent(relative).path
            let attributes = try manager.attributesOfItem(atPath: path)
            let type = attributes[.type] as? FileAttributeType
            switch type {
            case .typeDirectory?:
                continue
            case .typeRegular?:
                if let links = attributes[.referenceCount] as? NSNumber, links.intValue > 1 {
                    throw FetchError.unsafeArchive("'\(relative)' is a hard link")
                }
            default:
                throw FetchError.unsafeArchive("'\(relative)' is a link or special file")
            }
        }
    }
}
