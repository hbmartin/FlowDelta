import Foundation

/// Extracts downloaded archives, which are untrusted data, with the system `tar`.
///
/// Before extracting, it lists the archive and refuses absolute member names, `..` components, links, devices and
/// any warning `tar` prints while listing. It extracts into a directory that must not exist yet, without restoring
/// owners, and afterwards refuses any link or special file that appeared anyway. Nothing extracted is ever run.
public struct ArchiveExtractor: Sendable {
    /// Runs `tar` with arguments; tests replace it to feed listings real tools never print.
    public typealias Runner = @Sendable (URL, [String]) throws -> ProcessResult

    public let tar: URL
    private let runner: Runner

    public init(tar: URL, runner: @escaping Runner = { try ProcessRunner.run($0, $1) }) {
        self.tar = tar
        self.runner = runner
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
            let result = try runner(tar, ["-x", "-z", "-f", archive.path, "-C", destination.path, "--no-same-owner"])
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

    /// The listing's lines. Output that is not UTF-8 or lists nothing is refused rather than read as no members,
    /// which would let every check pass vacuously; so is any warning, whatever its encoding.
    private func list(_ archive: URL, verbose: Bool) throws -> [String] {
        let flags = verbose ? ["-t", "-v", "-z", "-f"] : ["-t", "-z", "-f"]
        let result = try runner(tar, flags + [archive.path])
        guard result.status == 0 else {
            throw FetchError.toolFailed(tool: "tar", status: result.status, message: result.standardErrorText)
        }
        guard result.standardError.allSatisfy({ $0 == 0x20 || (0x09 ... 0x0D).contains($0) }) else {
            let warnings = result.standardErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FetchError.unsafeArchive("tar warned while listing the archive: \(warnings)")
        }
        guard let text = String(bytes: result.standardOutput, encoding: .utf8) else {
            throw FetchError.unsafeArchive("tar listed member names that are not UTF-8")
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !lines.isEmpty else {
            throw FetchError.unsafeArchive("tar listed no members")
        }
        return lines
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
