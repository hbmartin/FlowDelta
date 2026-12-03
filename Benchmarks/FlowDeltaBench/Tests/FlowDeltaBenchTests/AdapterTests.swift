@testable import FlowDeltaBenchKit
import FlowDeltaCore
import Foundation
import XCTest

final class AdapterTests: XCTestCase {
    func testChangeGuardScoresLabelledChangesAndSkipsUnclearOnes() async throws {
        let result = try await ChangeGuardAdapter().run(dataset("changeguard"), context: fixtureContext())

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.counts["semanticsChanging"], 3)
        XCTAssertEqual(result.counts["semanticsPreserving"], 2)
        XCTAssertEqual(result.counts["unclear"], 1)
        XCTAssertEqual(result.counts["analysisErrors"], 0)
        let hidden = try XCTUnwrap(result.metrics["noiseSafety.hiddenChangingRate"])
        XCTAssertEqual(hidden.value, 0)
        XCTAssertEqual(hidden.limit, 0.02)
        XCTAssertEqual(hidden.direction, .lowerIsBetter)
        XCTAssertNotNil(result.metrics["noise.recall"])
        XCTAssertNotNil(result.metrics["editScript.meanOperations"])
        XCTAssertEqual(result.metrics["analysis.meanMilliseconds"]?.gate, BenchMetric.Gate.none)
        XCTAssertEqual(result.metrics["analysis.errorRate"]?.value, 0)
    }

    func testChangeGuardCountsFailedAnalysesAsWrongAnswersAndGatesTheirRate() async throws {
        let context = BenchContext(dataDirectory: TestPaths.fixtures, analyze: { _, _ in throw AnalysisFailure() })
        let result = try await ChangeGuardAdapter().run(dataset("changeguard"), context: context)

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.counts["analysisErrors"], 5)
        XCTAssertEqual(result.counts["hiddenChanging"], 3)
        XCTAssertEqual(result.metrics["noiseSafety.hiddenChangingRate"]?.value, 1)
        XCTAssertEqual(result.metrics["noise.recall"]?.value, 0)
        let errors = try XCTUnwrap(result.metrics["analysis.errorRate"])
        XCTAssertEqual(errors.value, 1)
        XCTAssertEqual(errors.limit, 0.01)
        XCTAssertTrue(errors.exceedsLimit)
    }

    func testCoReRefusesCodeFilesOutsideTheDataset() async throws {
        for codeFile in ["../../outside.py", "/etc/hosts", "nested/../../outside.py", ""] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let query = #"{"code_file": "\#(codeFile)", "funname": "f", "start": 1, "end": 2, "src": 1, "dst": 2, "#
                + #""groundtruth": true, "task_id": "control_x"}"#
            _ = try directory.write(query + "\n", to: "core/archive/prompts/control_Python_trace.jsonl")
            _ = try directory.write("", to: "core/archive/prompts/data_Python_trace.jsonl")
            do {
                _ = try await CoReAdapter().run(dataset("core"), context: BenchContext(dataDirectory: directory.url))
                XCTFail("'\(codeFile)' must be refused")
            } catch {
                XCTAssertTrue("\(error)".contains("code_file"), "\(error)")
            }
        }
    }

    func testChangeGuardSamplesAreStableAndLabelled() async throws {
        let adapter = ChangeGuardAdapter()
        let first = try await adapter.samples(dataset("changeguard"), context: fixtureContext(), limit: 3)
        let second = try await adapter.samples(dataset("changeguard"), context: fixtureContext(), limit: 3)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(first.first?.comparison.files.first?.language, .python)
    }

    func testCoReScoresControlAndDataQueries() async throws {
        let result = try await CoReAdapter().run(dataset("core"), context: fixtureContext())

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.counts["controlQueries"], 6)
        XCTAssertEqual(result.counts["dataQueries"], 7)
        XCTAssertEqual(result.counts["functions"], 1)
        XCTAssertEqual(result.counts["unresolvedFunctions"], 0)
        XCTAssertEqual(try XCTUnwrap(result.metrics["control.f1"]).value, 1, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(result.metrics["data.f1"]).value, 1, accuracy: 1e-12)
        XCTAssertEqual(result.counts["unresolvedDataQueries"], 0)
        XCTAssertEqual(result.metrics["data.resolutionRate"]?.value, 1)
    }

    func testCoReRejectsAnEmptyQueryCorpus() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        _ = try directory.write("", to: "core/archive/prompts/control_Python_trace.jsonl")
        _ = try directory.write("", to: "core/archive/prompts/data_Python_trace.jsonl")

        let result = try await CoReAdapter().run(dataset("core"), context: BenchContext(dataDirectory: directory.url))

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.message, "No CoRe queries to score.")
    }

    func testCoReFollowsNamedOutputsInsteadOfEveryWriteOnTheSameLine() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        _ = try directory.write("""
        def classify(x, pair):
            a, b = x, 0
            c = a + 1
            d, e = pair
            return a + b + c
        """, to: "raw_annotation/Python/code/probe.py")
        let source = CoReEndpoint(name: "x", line: 1)
        let query = CoReQuery(
            codeFile: "probe.py", functionName: "classify", start: 1, end: 5,
            source: source, destination: CoReEndpoint(name: "a", line: 2),
            groundTruth: true, taskID: "probe"
        )
        let program = try XCTUnwrap(CoReProgram(query: query, root: directory.url, limits: .default))
        XCTAssertEqual(program.flows(source, query.destination), true)
        XCTAssertEqual(program.flows(source, CoReEndpoint(name: "b", line: 2)), false)
        XCTAssertEqual(program.flows(source, CoReEndpoint(name: "c", line: 3)), true)
        XCTAssertNil(program.flows(source, CoReEndpoint(name: "d", line: 4)))
        XCTAssertNil(program.flows(CoReEndpoint(name: nil, line: 1), CoReEndpoint(name: nil, line: 2)))
    }

    func testCoReQueriesDecodeLinesAndVariableInstances() throws {
        let control = try JSONDecoder().decode(CoReQuery.self, from: Data("""
        {"code_file": "a.py", "funname": "f", "start": 1, "end": 4, "src": 2, "dst": 3, "groundtruth": true,
         "task_id": "control_a"}
        """.utf8))
        XCTAssertEqual(control.source, CoReEndpoint(name: nil, line: 2))
        let data = try JSONDecoder().decode(CoReQuery.self, from: Data("""
        {"code_file": "a.py", "funname": "f", "start": 1, "end": 4, "src": ["x", 2], "dst": ["y", 3],
         "groundtruth": false, "task_id": "data_a"}
        """.utf8))
        XCTAssertEqual(data.source, CoReEndpoint(name: "x", line: 2))
        XCTAssertEqual(data.destination, CoReEndpoint(name: "y", line: 3))
        XCTAssertFalse(data.groundTruth)
    }

    func testTanglesScoreConcernsAgainstTheirCommits() async throws {
        let repository = try TemporaryDirectory()
        defer { repository.remove() }
        let commits = try GitFixture.tangleRepository(at: repository)
        let entry = DatasetEntry(
            id: "flowdelta-tangles",
            name: "Tangles",
            status: .active,
            kind: .repositoryHistory,
            languages: ["swift"],
            metrics: [],
            source: "https://example.com",
            version: nil,
            license: DatasetLicense(spdx: "MIT", name: "MIT", url: "https://example.com/LICENSE", notes: nil),
            citation: nil,
            notes: nil,
            skipReason: nil,
            artifacts: nil,
            repositories: nil,
            tangles: [[commits.first, commits.second]]
        )

        let result = try await TangleAdapter().run(entry, context: fixtureContext(repositoryRoot: repository.url))

        XCTAssertEqual(result.status, .completed, result.message ?? "")
        XCTAssertEqual(result.counts["tangles"], 1)
        XCTAssertEqual(result.counts["scoredTangles"], 1)
        XCTAssertEqual(try XCTUnwrap(result.metrics["concerns.meanARI"]).value, 1, accuracy: 1e-12)
    }

    func testTanglesWithoutTheirCommitsFail() async throws {
        let empty = try TemporaryDirectory()
        defer { empty.remove() }
        let result = try await TangleAdapter().run(
            dataset("flowdelta-tangles"),
            context: fixtureContext(repositoryRoot: empty.url)
        )
        XCTAssertEqual(result.status, .failed)
        XCTAssertTrue(result.message?.contains("fetch-depth") == true, result.message ?? "")
        XCTAssertTrue(result.message?.contains("origin/main") == true, result.message ?? "")
    }

    func testRunnerCompletesFixtureDatasetsAndExplainsEverySkip() async throws {
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        let results = await BenchRunner(manifest: manifest, context: fixtureContext()).run(datasetID: nil)

        XCTAssertEqual(results.datasets["changeguard"]?.status, .completed)
        XCTAssertEqual(results.datasets["core"]?.status, .completed)
        XCTAssertEqual(results.datasets["pyref"]?.status, .skipped)
        XCTAssertEqual(results.datasets["gumtree-pairs"]?.status, .skipped)
        XCTAssertTrue(results.datasets["gumtree-pairs"]?.message?.contains("license") == true)
        XCTAssertEqual(results.datasets["flowdelta-tangles"]?.status, .skipped)
        for (id, result) in results.datasets where result.status == .skipped {
            XCTAssertFalse(result.message?.isEmpty ?? true, id)
        }
        XCTAssertEqual(Set(results.datasets.keys), Set(manifest.datasets.map(\.id)))
    }

    func testRunnerRunsOneDatasetWhenAsked() async throws {
        let manifest = try BenchManifest.load(from: TestPaths.manifest)
        let results = await BenchRunner(manifest: manifest, context: fixtureContext()).run(datasetID: "core")
        XCTAssertEqual(Array(results.datasets.keys), ["core"])
    }

    private func dataset(_ id: String) throws -> DatasetEntry {
        try XCTUnwrap(BenchManifest.load(from: TestPaths.manifest).datasets(matching: id).first)
    }

    private func fixtureContext(repositoryRoot: URL? = nil) -> BenchContext {
        BenchContext(dataDirectory: TestPaths.fixtures, repositoryRoot: repositoryRoot)
    }
}

private struct AnalysisFailure: Error {}
