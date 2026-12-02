@testable import FlowDeltaBenchKit
import Foundation
import XCTest

final class FetcherTests: XCTestCase {
    func testFetchWithoutNetworkPermissionRefusesBeforeDownloading() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let downloader = FakeDownloader(files: [:])
        let fetcher = DatasetFetcher(dataDirectory: directory.url, downloader: downloader)

        do {
            _ = try await fetcher.fetch([fileDataset(sha256: String(repeating: "0", count: 64))], allowNetwork: false)
            XCTFail("fetch without network permission must throw")
        } catch let error as FetchError {
            XCTAssertEqual(error, .networkNotAllowed)
            XCTAssertTrue(error.description.contains("--allow-network"))
        }
        XCTAssertEqual(downloader.requests, [])
    }

    func testMatchingChecksumStoresTheFileAndAMarker() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let payload = Data("{\"cases\": []}\n".utf8)
        let downloader = FakeDownloader(files: ["https://example.com/data.json": payload])
        let fetcher = DatasetFetcher(dataDirectory: directory.url, downloader: downloader)

        let outcomes = try await fetcher.fetch([fileDataset(sha256: SHA256Hex.digest(of: payload))], allowNetwork: true)

        XCTAssertEqual(outcomes, [FetchOutcome(dataset: "sample", status: .fetched, message: nil)])
        let stored = directory.url.appendingPathComponent("sample/annotations/data.json")
        XCTAssertEqual(try Data(contentsOf: stored), payload)
        let layout = DatasetLayout(dataDirectory: directory.url, datasetID: "sample")
        XCTAssertEqual(layout.recordedChecksum(of: "annotations"), SHA256Hex.digest(of: payload))
        let downloads = directory.url.appendingPathComponent(".downloads").path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: downloads)) ?? [], [])
    }

    func testChecksumMismatchIsRefusedAndLeavesNothingBehind() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let downloader = FakeDownloader(files: ["https://example.com/data.json": Data("tampered".utf8)])
        let fetcher = DatasetFetcher(dataDirectory: directory.url, downloader: downloader)
        let expected = String(repeating: "a", count: 64)

        do {
            _ = try await fetcher.fetch([fileDataset(sha256: expected)], allowNetwork: true)
            XCTFail("a checksum mismatch must throw")
        } catch let error as FetchError {
            guard case let .checksumMismatch(url, expectedSum, actual) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(url, "https://example.com/data.json")
            XCTAssertEqual(expectedSum, expected)
            XCTAssertEqual(actual, SHA256Hex.digest(of: Data("tampered".utf8)))
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.url.appendingPathComponent("sample/annotations").path
        ))
    }

    func testFetchSkipsDataWhoseChecksumIsAlreadyRecorded() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let payload = Data("cached".utf8)
        let downloader = FakeDownloader(files: ["https://example.com/data.json": payload])
        let fetcher = DatasetFetcher(dataDirectory: directory.url, downloader: downloader)
        let dataset = fileDataset(sha256: SHA256Hex.digest(of: payload))

        _ = try await fetcher.fetch([dataset], allowNetwork: true)
        let second = try await fetcher.fetch([dataset], allowNetwork: true)

        XCTAssertEqual(downloader.requests.count, 1)
        XCTAssertEqual(second.map(\.status), [.alreadyPresent])
    }

    func testStubsAndRepositoryHistoryNeedNoDownload() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let fetcher = DatasetFetcher(dataDirectory: directory.url, downloader: FakeDownloader(files: [:]))
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        let datasets = try ["gumtree-pairs", "flowdelta-tangles"].flatMap { try manifest.datasets(matching: $0) }

        let outcomes = try await fetcher.fetch(datasets, allowNetwork: true)

        XCTAssertEqual(outcomes.map(\.status), [.skipped, .skipped])
        XCTAssertTrue(outcomes[0].message?.contains("license") == true, "\(outcomes)")
    }

    func testTarArchiveIsExtractedIntoAFreshDirectory() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try TarFixture.gzip([
            .file("bench-1/code/a.py", "x = 1\n"),
            .directory("bench-1/empty/")
        ], in: directory)
        let downloader = FakeDownloader(files: ["https://example.com/a.tar.gz": archive])
        let fetcher = DatasetFetcher(
            dataDirectory: directory.url.appendingPathComponent("data"),
            downloader: downloader
        )
        let stale = directory.url.appendingPathComponent("data/sample/archive/stale.txt")
        try FileManager.default.createDirectory(
            at: stale.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("old".utf8).write(to: stale)

        _ = try await fetcher.fetch([archiveDataset(sha256: SHA256Hex.digest(of: archive))], allowNetwork: true)

        let extracted = directory.url.appendingPathComponent("data/sample/archive/bench-1/code/a.py")
        XCTAssertEqual(try String(contentsOf: extracted, encoding: .utf8), "x = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    func testArchivesThatEscapeOrLinkAreRefused() async throws {
        for (name, entry) in [
            ("parent", TarFixture.Entry.file("../escape.txt", "boom")),
            ("absolute", TarFixture.Entry.file("/tmp/flowdelta-bench-absolute.txt", "boom")),
            ("symlink", TarFixture.Entry.symlink("bench-1/link", target: "/etc/passwd")),
            ("hardlink", TarFixture.Entry.hardlink("bench-1/hard", target: "bench-1/a.py"))
        ] {
            let directory = try TemporaryDirectory(name)
            defer { directory.remove() }
            let archive = try TarFixture.gzip([.file("bench-1/a.py", "x = 1\n"), entry], in: directory)
            let downloader = FakeDownloader(files: ["https://example.com/a.tar.gz": archive])
            let data = directory.url.appendingPathComponent("data")
            let fetcher = DatasetFetcher(dataDirectory: data, downloader: downloader)
            do {
                _ = try await fetcher.fetch([archiveDataset(sha256: SHA256Hex.digest(of: archive))], allowNetwork: true)
                XCTFail("\(name): an unsafe archive must be refused")
            } catch let error as FetchError {
                guard case .unsafeArchive = error else {
                    return XCTFail("\(name): unexpected error \(error)")
                }
            }
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: data.appendingPathComponent("sample/archive").path),
                name
            )
            XCTAssertFalse(FileManager.default
                .fileExists(atPath: directory.url.appendingPathComponent("escape.txt").path))
        }
    }

    func testListingsThatAreNotUTF8OrEmptyOrWarnAreRefused() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try directory.write("not read by the fake tar", to: "a.tar.gz")
        let outputs: [(String, Data, Data)] = [
            ("non-UTF-8 names", Data([0x62, 0xFF, 0xFE, 0x0A]), Data()),
            ("an empty listing", Data(), Data()),
            ("a non-UTF-8 warning", Data("bench-1/a.py\n".utf8), Data([0xFF, 0x0A]))
        ]
        for (name, output, warning) in outputs {
            let extractor = ArchiveExtractor(tar: URL(fileURLWithPath: "/usr/bin/tar")) { _, _ in
                ProcessResult(status: 0, standardOutput: output, standardError: warning)
            }
            XCTAssertThrowsError(try extractor.validateListing(of: archive), name) { error in
                guard case FetchError.unsafeArchive = error else {
                    return XCTFail("\(name): unexpected error \(error)")
                }
            }
        }
    }

    private func fileDataset(sha256: String) -> DatasetEntry {
        DatasetEntry.sample(artifacts: [DatasetArtifact(
            name: "annotations",
            url: "https://example.com/data.json",
            sha256: sha256,
            format: .file,
            fileName: nil
        )])
    }

    private func archiveDataset(sha256: String) -> DatasetEntry {
        DatasetEntry.sample(artifacts: [DatasetArtifact(
            name: "archive",
            url: "https://example.com/a.tar.gz",
            sha256: sha256,
            format: .tarGzip,
            fileName: nil
        )])
    }
}

extension DatasetEntry {
    static func sample(id: String = "sample", artifacts: [DatasetArtifact]) -> DatasetEntry {
        DatasetEntry(
            id: id,
            name: "Sample",
            status: .active,
            kind: .download,
            languages: ["python"],
            metrics: [],
            source: "https://example.com",
            version: "1",
            license: DatasetLicense(spdx: "MIT", name: "MIT License", url: "https://example.com/LICENSE", notes: nil),
            citation: nil,
            notes: nil,
            skipReason: nil,
            artifacts: artifacts,
            repositories: nil,
            tangles: nil
        )
    }
}

/// Serves canned bytes for URLs and records what was requested.
final class FakeDownloader: ArtifactDownloader, @unchecked Sendable {
    private let files: [String: Data]
    private let lock = NSLock()
    private var recorded: [String] = []

    init(files: [String: Data]) {
        self.files = files
    }

    var requests: [String] {
        lock.withLock { recorded }
    }

    func download(_ url: URL, to destination: URL) async throws {
        lock.withLock { recorded.append(url.absoluteString) }
        guard let data = files[url.absoluteString] else {
            throw FetchError.downloadFailed(url: url.absoluteString, reason: "not found")
        }
        try data.write(to: destination)
    }
}
