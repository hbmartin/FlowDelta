@testable import FlowDeltaBenchKit
import Foundation
import XCTest

final class PyRefTests: XCTestCase {
    func testCSVReaderHandlesQuotedNewlinesAndDoubledQuotes() {
        let rows = CSVReader.rows(in: "a,b,c\r\n1,\"two\nlines \"\"quoted\"\"\",3\n4,,\"\"\n")
        XCTAssertEqual(rows, [["a", "b", "c"], ["1", "two\nlines \"quoted\"", "3"], ["4", "", ""]])
    }

    func testDescriptionsParseInEveryPyRefShape() throws {
        let commit = "https://github.com/dit/dit/commit/03506ef2d7839511ca4e0f6bee856a248a15f244"
        let cases: [(String, String, PyRefRefactoring.Key)] = [
            (
                "Rename Method",
                "Location: dit/algorithms/jsd.py\nThe method \"JSD\" is renamed to \"jensen_shannon_divergence\"",
                .init(
                    kind: .renameMethod,
                    file: "dit/algorithms/jsd.py",
                    method: "JSD",
                    detail: "jensen_shannon_divergence"
                )
            ),
            (
                "Rename Method",
                "Location: dit/distribution.py/Base\nThe method \"__repr__\" in the class \"Base\" is renamed to "
                    + "\"__str__\"",
                .init(kind: .renameMethod, file: "dit/distribution.py", method: "__repr__", detail: "__str__")
            ),
            (
                "Add Parameter",
                "Location: dit/npjdist.py/Joint\nThe parameter(s) \"prng\" in the class \"Joint\"is/are added to the "
                    + "method \"__init__\"",
                .init(kind: .addParameter, file: "dit/npjdist.py", method: "__init__", detail: nil)
            ),
            (
                "Remove Parameter",
                "Location: dit/a.py\nThe parameter(s) \"x,y\" is/are removed from the method \"f\" in the class \"C\"",
                .init(kind: .removeParameter, file: "dit/a.py", method: "f", detail: nil)
            ),
            (
                "Change/Rename Parameter",
                "Location: dit/a.py\nThe parameter(s) \"x\" of the method \"f\" is/are changed/renamed to \"y\"",
                .init(kind: .changeParameter, file: "dit/a.py", method: "f", detail: nil)
            ),
            (
                "Move Method",
                "Location: dit/a.py\nThe method \"f\" of the class \"C\"in the file \"dit/a.py\"is moved to the file "
                    + "\"dit/b.py\"",
                .init(kind: .moveMethod, file: "dit/a.py", method: "f", detail: "dit/b.py")
            )
        ]
        for (type, description, key) in cases {
            let row = try XCTUnwrap(PyRefRow(fields: [
                "commit": commit, "refactoring type": type, "description": description, "validation": "TP"
            ]))
            XCTAssertEqual(row.repository, "https://github.com/dit/dit")
            XCTAssertEqual(row.commit, "03506ef2d7839511ca4e0f6bee856a248a15f244")
            XCTAssertEqual(row.key, key, description)
            XCTAssertTrue(row.isTruePositive)
        }
    }

    func testRefactoringMinerDescriptionsParse() throws {
        let commit = "https://github.com/asyml/texar/commit/03506ef2d7839511ca4e0f6bee856a248a15f244"
        let cases: [(String, String, PyRefRefactoring.Key)] = [
            (
                "Rename Method",
                "Location: t/a_test.py\nRename Method\tpackage test_a(self T) : void renamed to package test_b(self T) "
                    + ": void in class org.t.a_test.T",
                .init(kind: .renameMethod, file: "t/a_test.py", method: "test_a", detail: "test_b")
            ),
            (
                "Add Parameter",
                "Location: ffmpeg/x.py\nAdd Parameter\tcwd : Any in method package run(mocker Any, cwd Any) : void "
                    + "from class org.ffmpeg.x.PyDummyClass1",
                .init(kind: .addParameter, file: "ffmpeg/x.py", method: "run", detail: nil)
            ),
            (
                "Remove Parameter",
                "Location: t/e.py\nRemove Parameter\tdim : Any in method package _build(self S, dim Any) : void from "
                    + "class org.t.e.S",
                .init(kind: .removeParameter, file: "t/e.py", method: "_build", detail: nil)
            ),
            (
                "Move Method",
                "Location: t/core/layers.py\nMove Method\tpackage f() : void from class org.t.core.layers.PyDummy1 to "
                    + "package f() : void from class org.t.core.utils.PyDummy2",
                .init(kind: .moveMethod, file: "t/core/layers.py", method: "f", detail: "t/core/utils.py")
            )
        ]
        for (type, description, key) in cases {
            let row = try XCTUnwrap(PyRefRow(fields: [
                "commit": commit, "refactoring type": type, "description": description, "validation": "TP"
            ]))
            XCTAssertEqual(row.key, key, description)
        }
    }

    func testOtherTypesAndUnknownShapesAreNotScored() throws {
        let commit = "https://github.com/asyml/texar/commit/03506ef2d7839511ca4e0f6bee856a248a15f244"
        let unknown = try XCTUnwrap(PyRefRow(fields: [
            "commit": commit, "refactoring type": "Rename Method", "validation": "TP",
            "description": "Location: nan\nThe method \"a\" is renamed to \"b\""
        ]))
        XCTAssertNil(unknown.key)
        XCTAssertTrue(unknown.isSupportedType)
        let extract = try XCTUnwrap(PyRefRow(fields: [
            "commit": commit, "refactoring type": "Extract Method", "validation": "FP",
            "description": "Location: t.py\nThe method \"a\" is extracted"
        ]))
        XCTAssertFalse(extract.isSupportedType)
        XCTAssertNil(PyRefRow(fields: ["commit": "not a commit", "refactoring type": "Rename Method"]))
    }

    func testAdapterScoresRenamesAndParametersInARepository() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let repository = try TemporaryDirectory()
        defer { repository.remove() }
        let commit = try GitFixture.pythonRefactoringRepository(at: repository)
        let dataset = DatasetEntry.pyref(repositoryURL: "https://example.com/team/shapes.git")
        let data = directory.url.appendingPathComponent("data", isDirectory: true)
        let layout = DatasetLayout(dataDirectory: data, datasetID: dataset.id)
        try FileManager.default.createDirectory(
            at: layout.repositoryDirectory("shapes").deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: repository.url, to: layout.repositoryDirectory("shapes"))
        let url = "https://example.com/team/shapes/commit/\(commit)"
        let oracle = #"""
        commit,refactoring type,description,tool,validation,note
        \#(url),Rename Method,"Location: shapes.py
        The method ""area"" is renamed to ""surface""",PyRef,TP,
        \#(url),Add Parameter,"Location: shapes.py
        The parameter(s) ""scale""is/are added to the method ""perimeter""",PyRef,TP,
        \#(url),Rename Method,"Location: shapes.py
        The method ""describe"" is renamed to ""explain""",PyRef,TP,
        \#(url),Remove Parameter,"Location: shapes.py
        The parameter(s) ""unit""is/are removed from the method ""perimeter""",PyRef,FP,
        \#(url),Extract Method,"Location: shapes.py
        The method ""helper"" is extracted",PyRef,TP,
        """#
        _ = try TemporaryDirectory.write(
            oracle,
            to: layout.artifactDirectory("oracle").appendingPathComponent("dataset.csv")
        )

        let result = try await PyRefAdapter().run(dataset, context: BenchContext(dataDirectory: data))

        XCTAssertEqual(result.status, .completed, result.message ?? "")
        XCTAssertEqual(result.counts["oracleRows"], 5)
        XCTAssertEqual(result.counts["scoredRows"], 4)
        XCTAssertEqual(result.counts["unsupportedRows"], 1)
        XCTAssertEqual(result.counts["analyzedCommits"], 1)
        XCTAssertEqual(result.metrics["refactoring.recall"]?.value ?? -1, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(result.metrics["refactoring.precision"]?.value, 1)
        XCTAssertEqual(result.metrics["renameMethod.recall"]?.value, 0.5)
        XCTAssertEqual(result.metrics["addParameter.recall"]?.value, 1)
        let samples = try await PyRefAdapter().samples(dataset, context: BenchContext(dataDirectory: data), limit: 5)
        XCTAssertEqual(samples.map(\.id), ["shapes-\(commit.prefix(10))"])
    }

    func testMissingCommitsAreCountedNotFatal() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let repository = try TemporaryDirectory()
        defer { repository.remove() }
        _ = try GitFixture.pythonRefactoringRepository(at: repository)
        let dataset = DatasetEntry.pyref(repositoryURL: "https://example.com/team/shapes.git")
        let layout = DatasetLayout(dataDirectory: directory.url, datasetID: dataset.id)
        try FileManager.default.createDirectory(
            at: layout.root.appendingPathComponent("repositories"),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: repository.url, to: layout.repositoryDirectory("shapes"))
        let missing = String(repeating: "ab", count: 20)
        _ = try TemporaryDirectory.write(#"""
        commit,refactoring type,description,tool,validation,note
        https://example.com/team/shapes/commit/\#(missing),Rename Method,"Location: shapes.py
        The method ""a"" is renamed to ""b""",PyRef,TP,
        """#, to: layout.artifactDirectory("oracle").appendingPathComponent("dataset.csv"))

        let result = try await PyRefAdapter().run(dataset, context: BenchContext(dataDirectory: directory.url))

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.counts["missingCommits"], 1)
        XCTAssertEqual(result.metrics["refactoring.recall"]?.value, 0)
    }

    func testFetchClonesEachRepositoryOnce() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let cloner = FakeCloner()
        let dataset = DatasetEntry.pyref(repositoryURL: "https://example.com/team/shapes.git", artifacts: [])
        let fetcher = DatasetFetcher(
            dataDirectory: directory.url,
            downloader: FakeDownloader(files: [:]),
            cloner: cloner
        )
        let layout = DatasetLayout(dataDirectory: directory.url, datasetID: dataset.id)
        XCTAssertNotNil(layout.missingReason(for: dataset))

        let first = try await fetcher.fetch([dataset], allowNetwork: true)
        let second = try await fetcher.fetch([dataset], allowNetwork: true)

        XCTAssertEqual(cloner.clones, ["https://example.com/team/shapes.git"])
        XCTAssertEqual(first.map(\.status), [.fetched])
        XCTAssertEqual(second.map(\.status), [.alreadyPresent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.repositoryDirectory("shapes").path))
        XCTAssertNil(layout.missingReason(for: dataset))
        let downloads = directory.url.appendingPathComponent(".downloads").path
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: downloads), [])
    }
}

extension DatasetEntry {
    static func pyref(repositoryURL: String, artifacts: [DatasetArtifact]? = nil) -> DatasetEntry {
        DatasetEntry(
            id: "pyref",
            name: "PyRef",
            status: .active,
            kind: .downloadWithRepositories,
            languages: ["python"],
            metrics: [],
            source: "https://example.com",
            version: "1",
            license: DatasetLicense(spdx: "MIT", name: "MIT License", url: "https://example.com/LICENSE", notes: nil),
            citation: nil,
            notes: nil,
            skipReason: nil,
            artifacts: artifacts ?? [DatasetArtifact(
                name: "oracle",
                url: "https://example.com/dataset.csv",
                sha256: String(repeating: "0", count: 64),
                format: .file,
                fileName: "dataset.csv"
            )],
            repositories: [DatasetRepository(name: "shapes", url: repositoryURL)],
            tangles: nil
        )
    }
}

extension TemporaryDirectory {
    static func write(_ text: String, to file: URL) throws -> URL {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }
}

/// Records clone requests and creates an empty directory in place of each repository.
final class FakeCloner: RepositoryCloner, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var clones: [String] {
        lock.withLock { recorded }
    }

    func clone(_ url: URL, into destination: URL) throws {
        lock.withLock { recorded.append(url.absoluteString) }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: destination.appendingPathComponent("HEAD"))
    }
}
