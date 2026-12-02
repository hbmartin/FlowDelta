import FlowDeltaCore
import Foundation

/// Reads files from a repository's working tree, as they are on disk.
///
/// Files are read as-is: Git's clean filters, end-of-line conversion and textconv are not applied. A symbolic link
/// reads as its target path, which is what Git stores for it.
struct WorkingTreeReader: Sendable {
    /// The top level of the working tree, which Git's paths are relative to.
    let rootURL: URL

    /// Lists untracked files that are not ignored, relative to the top level.
    func untrackedPaths(runner: GitCommandRunner) async throws -> [String] {
        try await GitRawDiff.parsePaths(
            runner.run(["ls-files", "--others", "--exclude-standard", "-z"], in: rootURL)
        )
    }

    /// Reads one file, checking the blob limit against its size before reading it. A file that cannot be read, such as
    /// one removed after git listed it, throws `workingTreeFileUnreadable` naming its path.
    func snapshot(path: String, language: SourceLanguage, limit: Int) throws -> SourceSnapshot {
        let url = rootURL.appendingPathComponent(path, isDirectory: false)
        let data: Data
        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                data = try Data(FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8)
            } else {
                guard values.isRegularFile == true else {
                    throw GitRevisionProviderError.workingTreeFileUnreadable(
                        path: path, reason: "Expected a regular file or symbolic link."
                    )
                }
                try Self.checkSize(values.fileSize ?? 0, path: path, limit: limit)
                data = try Data(contentsOf: url)
            }
        } catch let error as GitRevisionProviderError {
            throw error
        } catch {
            throw GitRevisionProviderError.workingTreeFileUnreadable(path: path, reason: error.localizedDescription)
        }
        // A link target, or a file that grew after it was measured, is checked once it is read.
        try Self.checkSize(data.count, path: path, limit: limit)
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: path)
        }
        return SourceSnapshot(path: path, revision: .workingTree, language: language, text: text)
    }

    private static func checkSize(_ size: Int, path: String, limit: Int) throws {
        guard size <= limit else {
            throw GitRevisionProviderError.blobLimitExceeded(path: path, limit: limit, actual: size)
        }
    }
}
