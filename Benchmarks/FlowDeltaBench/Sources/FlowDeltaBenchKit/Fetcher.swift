import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public enum FetchError: Error, Hashable, Sendable, CustomStringConvertible {
    case networkNotAllowed
    case checksumMismatch(url: String, expected: String, actual: String)
    case downloadFailed(url: String, reason: String)
    case unsafeArchive(String)
    case toolNotFound(String)
    case toolFailed(tool: String, status: Int32, message: String)

    public var description: String {
        switch self {
        case .networkNotAllowed:
            "fetch downloads datasets from the network; pass --allow-network to allow it"
        case let .checksumMismatch(url, expected, actual):
            "refusing \(url): its SHA-256 is \(actual), but datasets.json pins \(expected)"
        case let .downloadFailed(url, reason):
            "could not download \(url): \(reason)"
        case let .unsafeArchive(reason):
            "refusing an unsafe archive: \(reason)"
        case let .toolNotFound(tool):
            "\(tool) was not found on PATH"
        case let .toolFailed(tool, status, message):
            "\(tool) exited with status \(status): \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}

/// What fetching one dataset did.
public struct FetchOutcome: Hashable, Sendable {
    public enum Status: String, Hashable, Sendable {
        case fetched
        case alreadyPresent
        case skipped
    }

    public let dataset: String
    public let status: Status
    public let message: String?
}

/// Downloads one URL to a local file.
public protocol ArtifactDownloader: Sendable {
    /// Writes the body of `url` to `destination`, which does not exist yet.
    func download(_ url: URL, to destination: URL) async throws
}

/// Downloads over HTTPS with a generic user agent that names neither the user nor the repository.
public struct URLSessionDownloader: ArtifactDownloader {
    public static let userAgent = "Mozilla/5.0 (compatible; dataset-fetch/1.0)"

    public init() {}

    public func download(_ url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 600
        let source = url.absoluteString
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let task = URLSession.shared.downloadTask(with: request) { location, response, error in
                if let error {
                    continuation.resume(throwing: FetchError.downloadFailed(url: source, reason: "\(error)"))
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, let location else {
                    continuation.resume(throwing: FetchError.downloadFailed(url: source, reason: "HTTP \(status)"))
                    return
                }
                do {
                    // The session deletes its temporary file when this handler returns.
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            task.resume()
        }
    }
}

/// Downloads each dataset's pinned artifacts, verifies their checksums and stores them under the data directory.
public struct DatasetFetcher: Sendable {
    public let dataDirectory: URL
    public let downloader: any ArtifactDownloader
    public let cloner: any RepositoryCloner
    private let log: @Sendable (String) -> Void

    public init(
        dataDirectory: URL,
        downloader: any ArtifactDownloader = URLSessionDownloader(),
        cloner: any RepositoryCloner = GitRepositoryCloner(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.dataDirectory = dataDirectory
        self.downloader = downloader
        self.cloner = cloner
        self.log = log
    }

    /// Fetches `datasets` in order. Without `allowNetwork` it throws before touching the network or the disk.
    public func fetch(_ datasets: [DatasetEntry], allowNetwork: Bool) async throws -> [FetchOutcome] {
        guard allowNetwork else {
            throw FetchError.networkNotAllowed
        }
        var outcomes: [FetchOutcome] = []
        for dataset in datasets {
            try await outcomes.append(fetch(dataset))
        }
        return outcomes
    }

    private func fetch(_ dataset: DatasetEntry) async throws -> FetchOutcome {
        if dataset.status == .stub {
            return FetchOutcome(dataset: dataset.id, status: .skipped, message: dataset.skipReason)
        }
        if dataset.kind == .repositoryHistory {
            return FetchOutcome(
                dataset: dataset.id,
                status: .skipped,
                message: "uses this repository's history, which needs no download"
            )
        }
        let layout = DatasetLayout(dataDirectory: dataDirectory, datasetID: dataset.id)
        var fetchedAny = false
        for artifact in dataset.artifacts ?? [] {
            if layout.recordedChecksum(of: artifact.name) == artifact.sha256,
               FileManager.default.fileExists(atPath: layout.artifactDirectory(artifact.name).path)
            {
                log("\(dataset.id)/\(artifact.name): already fetched at \(artifact.sha256)")
                continue
            }
            try await fetch(artifact, layout: layout)
            fetchedAny = true
        }
        for repository in dataset.repositories ?? [] {
            if FileManager.default.fileExists(atPath: layout.repositoryDirectory(repository.name).path) {
                log("\(dataset.id)/\(repository.name): already cloned")
                continue
            }
            try clone(repository, layout: layout)
            fetchedAny = true
        }
        return FetchOutcome(dataset: dataset.id, status: fetchedAny ? .fetched : .alreadyPresent, message: nil)
    }

    /// Clones into a scratch directory first, so an interrupted clone never looks complete.
    private func clone(_ repository: DatasetRepository, layout: DatasetLayout) throws {
        guard let url = URL(string: repository.url) else {
            throw FetchError.downloadFailed(url: repository.url, reason: "not a URL")
        }
        let manager = FileManager.default
        let downloads = dataDirectory.appendingPathComponent(".downloads", isDirectory: true)
        try manager.createDirectory(at: downloads, withIntermediateDirectories: true)
        let partial = downloads.appendingPathComponent("\(layout.datasetID)-\(repository.name)-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: partial) }

        log("\(layout.datasetID)/\(repository.name): cloning \(repository.url)")
        try cloner.clone(url, into: partial)
        let destination = layout.repositoryDirectory(repository.name)
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: partial, to: destination)
    }

    private func fetch(_ artifact: DatasetArtifact, layout: DatasetLayout) async throws {
        guard let url = URL(string: artifact.url), url.scheme == "https" else {
            throw FetchError.downloadFailed(url: artifact.url, reason: "not an https URL")
        }
        let manager = FileManager.default
        let downloads = dataDirectory.appendingPathComponent(".downloads", isDirectory: true)
        try manager.createDirectory(at: downloads, withIntermediateDirectories: true)
        let partial = downloads.appendingPathComponent("\(layout.datasetID)-\(artifact.name)-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: partial) }

        log("\(layout.datasetID)/\(artifact.name): downloading \(artifact.url)")
        try await downloader.download(url, to: partial)
        let actual = try SHA256Hex.digest(ofFileAt: partial)
        guard actual == artifact.sha256 else {
            throw FetchError.checksumMismatch(url: artifact.url, expected: artifact.sha256, actual: actual)
        }

        // Replace any earlier copy with a fresh directory, and record the checksum only once it is complete.
        let destination = layout.artifactDirectory(artifact.name)
        try? manager.removeItem(at: layout.checksumMarker(artifact.name))
        try? manager.removeItem(at: destination)
        try manager.createDirectory(at: layout.root, withIntermediateDirectories: true)
        switch artifact.format {
        case .file:
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try manager.moveItem(at: partial, to: destination.appendingPathComponent(artifact.storedFileName))
        case .tarGzip:
            try ArchiveExtractor.system().extractTarGzip(partial, into: destination)
        }
        try Data((artifact.sha256 + "\n").utf8).write(to: layout.checksumMarker(artifact.name))
        log("\(layout.datasetID)/\(artifact.name): verified SHA-256 \(actual)")
    }
}
