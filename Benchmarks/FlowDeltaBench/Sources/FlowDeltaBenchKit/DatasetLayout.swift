import Foundation

/// Where one dataset's fetched data lives under the data directory:
///
/// - `<data>/<dataset>/<artifact>/`: a downloaded file, or an extracted archive;
/// - `<data>/<dataset>/<artifact>.sha256`: the checksum the artifact was fetched with;
/// - `<data>/<dataset>/repositories/<name>.git`: bare clones of the repositories the dataset's cases come from.
public struct DatasetLayout: Hashable, Sendable {
    public let dataDirectory: URL
    public let datasetID: String

    public init(dataDirectory: URL, datasetID: String) {
        self.dataDirectory = dataDirectory
        self.datasetID = datasetID
    }

    public var root: URL {
        dataDirectory.appendingPathComponent(datasetID, isDirectory: true)
    }

    public func artifactDirectory(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: true)
    }

    func checksumMarker(_ name: String) -> URL {
        root.appendingPathComponent("\(name).sha256", isDirectory: false)
    }

    /// The checksum recorded when the artifact was fetched, or nil when it was not fetched, as with fixtures.
    public func recordedChecksum(of name: String) -> String? {
        guard let data = try? Data(contentsOf: checksumMarker(name)) else { return nil }
        return String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func repositoryDirectory(_ name: String) -> URL {
        root.appendingPathComponent("repositories", isDirectory: true)
            .appendingPathComponent("\(name).git", isDirectory: true)
    }

    /// Whether every artifact of `dataset` is present and, when its checksum was recorded, fetched at the pinned
    /// checksum, and every repository is cloned. Returns the reason when not.
    public func missingReason(for dataset: DatasetEntry) -> String? {
        for artifact in dataset.artifacts ?? [] {
            let directory = artifactDirectory(artifact.name)
            guard FileManager.default.fileExists(atPath: directory.path) else {
                return "\(dataset.id) is not fetched (no \(directory.path)); run `flowdelta-bench fetch --allow-network`"
            }
            if let recorded = recordedChecksum(of: artifact.name), recorded != artifact.sha256 {
                return "\(dataset.id) artifact \(artifact.name) was fetched at \(recorded), not the pinned "
                    + "\(artifact.sha256); fetch it again"
            }
        }
        for repository in dataset.repositories ?? [] {
            let directory = repositoryDirectory(repository.name)
            guard FileManager.default.fileExists(atPath: directory.path) else {
                return "\(dataset.id) repository \(repository.name) is not cloned (no \(directory.path)); run "
                    + "`flowdelta-bench fetch --allow-network`"
            }
        }
        return nil
    }
}
