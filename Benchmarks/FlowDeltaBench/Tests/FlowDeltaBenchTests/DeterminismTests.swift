@testable import FlowDeltaBenchKit
import FlowDeltaCore
import Foundation
import XCTest

final class DeterminismTests: XCTestCase {
    func testDigestsAreStableWithinAProcess() throws {
        let samples = [BenchSample(id: "clamp", comparison: .single(
            path: "clamp.py",
            language: .python,
            old: "def clamp(x):\n    if x < 0:\n        return 0\n    return x\n",
            new: "def clamp(x):\n    if x <= 0:\n        return 0\n    return x\n"
        ))]
        let first = try DeterminismCheck.digests(of: samples, limits: .default)
        let second = try DeterminismCheck.digests(of: samples, limits: .default)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first["clamp"]?.count, 64)
    }

    func testComparisonNamesSamplesWhoseDigestsDiffer() {
        let report = DeterminismCheck.compare([
            ["a": "1", "b": "2", "c": "3"],
            ["a": "1", "b": "9", "c": "3"],
            ["a": "1", "b": "2"]
        ])
        XCTAssertFalse(report.isDeterministic)
        XCTAssertEqual(report.runs, 3)
        XCTAssertEqual(report.samples, 3)
        XCTAssertEqual(report.differing, ["b", "c"])
        XCTAssertTrue(report.summary().contains("b"))
    }

    func testIdenticalRunsAreDeterministic() {
        let report = DeterminismCheck.compare([["a": "1"], ["a": "1"]])
        XCTAssertTrue(report.isDeterministic)
        XCTAssertEqual(report.differing, [])
    }

    func testSeparateProcessesAgreeOnFixtureSamples() throws {
        let executable = TestPaths.packageRoot.appendingPathComponent(".build/debug/flowdelta-bench")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("build the flowdelta-bench executable first (swift build)")
        }
        let report = try DeterminismCheck.run(
            executable: executable,
            arguments: [
                "--manifest", TestPaths.manifest.path, "--data-dir", TestPaths.fixtures.path, "--dataset",
                "changeguard", "--sample", "3"
            ],
            runs: 2
        )
        XCTAssertTrue(report.isDeterministic, report.summary())
        XCTAssertEqual(report.samples, 3)
    }
}
