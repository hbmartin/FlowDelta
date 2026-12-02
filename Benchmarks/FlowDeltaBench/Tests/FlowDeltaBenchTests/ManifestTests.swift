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

    private func decode(_ text: String) throws -> BenchManifest {
        try JSONDecoder().decode(BenchManifest.self, from: Data(text.utf8))
    }
}
