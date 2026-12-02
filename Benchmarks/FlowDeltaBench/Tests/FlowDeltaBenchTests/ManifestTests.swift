@testable import FlowDeltaBenchKit
import Foundation
import XCTest

final class ManifestTests: XCTestCase {
    func testCommittedManifestIsValid() throws {
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        XCTAssertEqual(manifest.schemaVersion, BenchManifest.currentSchemaVersion)
        XCTAssertNoThrow(try manifest.validate())
    }

    func testEveryDatasetRecordsALicenseAndASourceLink() throws {
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        XCTAssertFalse(manifest.datasets.isEmpty)
        for dataset in manifest.datasets {
            XCTAssertFalse(dataset.license.name.isEmpty, dataset.id)
            XCTAssertTrue(dataset.source.hasPrefix("https://"), dataset.id)
            if dataset.status == .active {
                XCTAssertNotNil(dataset.license.url, dataset.id)
                XCTAssertNotNil(dataset.license.spdx, dataset.id)
            } else {
                XCTAssertNotNil(dataset.skipReason, dataset.id)
            }
        }
    }

    func testManifestCoversEveryCandidateDataset() throws {
        let ids = try Set(BenchManifest.load(from: TestPaths.manifest).datasets.map(\.id))
        XCTAssertTrue(
            ids.isSuperset(of: [
                "changeguard", "core", "atomiccommitbench", "flowdelta-tangles", "pyref", "refdiff-js",
                "gumtree-pairs"
            ]),
            "\(ids.sorted())"
        )
    }

    func testValidationRejectsUnpinnedOrMalformedArtifacts() throws {
        let manifest = try decode("""
        {"schemaVersion": 1, "datasets": [
          {"id": "Bad Id", "name": "x", "status": "active", "kind": "download", "languages": [], "metrics": [],
           "source": "http://example.com", "license": {"name": ""},
           "artifacts": [{"name": "a", "url": "http://example.com/a", "sha256": "abc", "format": "file"}]},
          {"id": "dup", "name": "x", "status": "stub", "kind": "download", "languages": [], "metrics": [],
           "source": "https://example.com", "license": {"name": "MIT"}},
          {"id": "dup", "name": "y", "status": "stub", "kind": "download", "languages": [], "metrics": [],
           "source": "https://example.com", "license": {"name": "MIT"}, "skipReason": "later"}
        ]}
        """)
        XCTAssertThrowsError(try manifest.validate()) { error in
            let problems = (error as? ManifestError)?.problems ?? []
            XCTAssertTrue(problems.contains { $0.contains("Bad Id") && $0.contains("identifier") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("https") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("SHA-256") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("license") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("dup") && $0.contains("more than once") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("skip reason") }, "\(problems)")
        }
    }

    func testLookupNamesUnknownDatasets() throws {
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        XCTAssertEqual(try manifest.datasets(matching: "core").map(\.id), ["core"])
        XCTAssertEqual(try manifest.datasets(matching: nil).count, manifest.datasets.count)
        XCTAssertThrowsError(try manifest.datasets(matching: "nope")) { error in
            XCTAssertTrue("\(error)".contains("nope"))
        }
    }

    func testValidationRejectsUnsafeRepositoryAndStoredFileNames() throws {
        let manifest = try decode("""
        {"schemaVersion": 1, "datasets": [
          {"id": "unsafe", "name": "x", "status": "active", "kind": "download-with-repositories", "languages": [],
           "metrics": [], "source": "https://example.com",
           "license": {"spdx": "MIT", "name": "MIT", "url": "https://example.com/LICENSE"},
           "artifacts": [{"name": "a", "url": "https://example.com/.hidden", "format": "file",
                          "sha256": "\(String(repeating: "0", count: 64))"}],
           "repositories": [{"name": "../escape", "url": "https://example.com/r.git"},
                            {"name": ".git", "url": "https://example.com/s.git"}]}
        ]}
        """)
        XCTAssertThrowsError(try manifest.validate()) { error in
            let problems = (error as? ManifestError)?.problems ?? []
            XCTAssertTrue(problems.contains { $0.contains("'../escape'") && $0.contains("plain") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("'.git'") && $0.contains("plain") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains(".hidden") && $0.contains("file name") }, "\(problems)")
        }
    }

    /// Tangles must survive a squash or rebase merge, so they may only name commits already on main.
    func testTangleCommitsAreReachableFromOriginMain() throws {
        let git = try XCTUnwrapTool("git")
        let root = TestPaths.repositoryRoot.path
        let main = try ProcessRunner.run(git, ["-C", root, "rev-parse", "--verify", "--quiet", "origin/main^{commit}"])
        try XCTSkipIf(main.status != 0, "no origin/main in this clone")
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        let commits = manifest.datasets.flatMap { ($0.tangles ?? []).flatMap(\.self) }
        XCTAssertFalse(commits.isEmpty)
        for commit in commits {
            let result = try ProcessRunner.run(git, ["-C", root, "merge-base", "--is-ancestor", commit, "origin/main"])
            XCTAssertEqual(result.status, 0, "\(commit) is not reachable from origin/main")
        }
    }

    private func decode(_ text: String) throws -> BenchManifest {
        try JSONDecoder().decode(BenchManifest.self, from: Data(text.utf8))
    }
}
