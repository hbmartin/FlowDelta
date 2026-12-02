import ArgumentParser
@testable import FlowDeltaBenchCommands
@testable import FlowDeltaBenchKit
import Foundation
import XCTest

final class CommandTests: XCTestCase {
    func testFetchWithoutAllowNetworkIsRefusedAsAUsageError() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        XCTAssertThrowsError(try BenchCommand.parseAsRoot([
            "fetch", "--manifest", TestPaths.manifest.path, "--data-dir", directory.url.path
        ])) { error in
            XCTAssertTrue(
                BenchCommand.message(for: error).contains("--allow-network"),
                BenchCommand.message(for: error)
            )
            XCTAssertEqual(BenchCommand.exitCode(for: error), .validationFailure)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.url.path), [])
    }

    func testFetchAcceptsAllowNetwork() throws {
        let command = try BenchCommand.parseAsRoot(["fetch", "--allow-network", "--dataset", "core"])
        let fetch = try XCTUnwrap(command as? FetchCommand)
        XCTAssertTrue(fetch.allowNetwork)
        XCTAssertEqual(fetch.dataset, "core")
    }

    func testRunWritesResultsForTheFixtures() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let output = directory.url.appendingPathComponent("results.json")
        var command = try XCTUnwrap(BenchCommand.parseAsRoot([
            "run", "--manifest", TestPaths.manifest.path, "--data-dir", TestPaths.fixtures.path, "--dataset", "core",
            "--output", output.path
        ]) as? RunCommand)

        try await command.run()

        let results = try BenchResults.decode(from: Data(contentsOf: output))
        XCTAssertEqual(results.datasets["core"]?.status, .completed)
        XCTAssertNotNil(results.datasets["core"]?.metrics["control.f1"])
    }

    func testUnknownDatasetIsRefused() async throws {
        var command = try XCTUnwrap(BenchCommand.parseAsRoot([
            "run", "--manifest", TestPaths.manifest.path, "--data-dir", TestPaths.fixtures.path, "--dataset", "nope"
        ]) as? RunCommand)
        do {
            try await command.run()
            XCTFail("an unknown dataset must be refused")
        } catch {
            XCTAssertTrue("\(error)".contains("nope"))
        }
    }

    func testCompareFailsOnARegressionAndPassesOnEqualResults() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let baseline = try write(results(f1: 0.9), to: "baseline.json", in: directory)
        let same = try write(results(f1: 0.89), to: "same.json", in: directory)
        let worse = try write(results(f1: 0.8), to: "worse.json", in: directory)

        var passing = try XCTUnwrap(BenchCommand.parseAsRoot(["compare", baseline.path, same.path]) as? CompareCommand)
        try await passing.run()

        var failing = try XCTUnwrap(BenchCommand.parseAsRoot([
            "compare", baseline.path, worse.path, "--tolerance", "0.02"
        ]) as? CompareCommand)
        do {
            try await failing.run()
            XCTFail("a regression must fail")
        } catch {
            XCTAssertEqual(BenchCommand.exitCode(for: error), .failure)
        }

        var lenient = try XCTUnwrap(BenchCommand.parseAsRoot([
            "compare", baseline.path, worse.path, "--tolerance", "0.2"
        ]) as? CompareCommand)
        try await lenient.run()
    }

    func testRunExitsWithItsOwnCodeWhenEveryDatasetIsSkipped() async throws {
        let arguments = [
            "run", "--manifest", TestPaths.manifest.path, "--data-dir", TestPaths.fixtures.path, "--dataset", "pyref"
        ]
        var strict = try XCTUnwrap(BenchCommand.parseAsRoot(arguments) as? RunCommand)
        do {
            try await strict.run()
            XCTFail("a run where nothing ran must fail")
        } catch {
            XCTAssertEqual(BenchCommand.exitCode(for: error), ExitCode(RunVerdict.nothingRanExitCode))
        }

        var lenient = try XCTUnwrap(BenchCommand.parseAsRoot(arguments + ["--allow-skipped"]) as? RunCommand)
        try await lenient.run()
    }

    func testCompareWithADatasetIgnoresTheOthersInTheBaseline() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var both = results(f1: 0.9)
        both = BenchResults(datasets: both.datasets.merging([
            "changeguard": DatasetResult(
                status: .completed,
                message: nil,
                metrics: ["noiseSafety.hiddenChangingRate": .rate(0, direction: .lowerIsBetter)],
                counts: [:]
            )
        ]) { first, _ in first })
        let baseline = try write(both, to: "baseline.json", in: directory)
        let core = try write(results(f1: 0.9), to: "core.json", in: directory)

        var everything = try XCTUnwrap(BenchCommand.parseAsRoot([
            "compare",
            baseline.path,
            core.path
        ]) as? CompareCommand)
        do {
            try await everything.run()
            XCTFail("a dataset missing from the results must fail")
        } catch {
            XCTAssertEqual(BenchCommand.exitCode(for: error), .failure)
        }
        var limited = try XCTUnwrap(BenchCommand.parseAsRoot([
            "compare", baseline.path, core.path, "--dataset", "core"
        ]) as? CompareCommand)
        try await limited.run()

        var absent = try XCTUnwrap(BenchCommand.parseAsRoot([
            "compare", baseline.path, core.path, "--dataset", "pyref"
        ]) as? CompareCommand)
        do {
            try await absent.run()
            XCTFail("comparing a dataset neither file has must fail")
        } catch {
            XCTAssertEqual(BenchCommand.exitCode(for: error), .failure)
        }
    }

    func testCompareRejectsANegativeTolerance() {
        XCTAssertThrowsError(try BenchCommand.parseAsRoot(["compare", "a.json", "b.json", "--tolerance", "-1"]))
    }

    private func results(f1: Double) -> BenchResults {
        BenchResults(datasets: ["core": DatasetResult(
            status: .completed,
            message: nil,
            metrics: ["control.f1": .rate(f1, direction: .higherIsBetter)],
            counts: [:]
        )])
    }

    private func write(_ results: BenchResults, to name: String, in directory: TemporaryDirectory) throws -> URL {
        let url = directory.url.appendingPathComponent(name)
        try results.encoded().write(to: url)
        return url
    }
}
