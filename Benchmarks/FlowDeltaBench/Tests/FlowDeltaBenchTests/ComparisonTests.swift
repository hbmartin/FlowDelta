@testable import FlowDeltaBenchKit
import Foundation
import XCTest

final class ComparisonTests: XCTestCase {
    func testAbsoluteDropBeyondToleranceRegresses() {
        let comparison = compare(
            baseline: ["f1": .rate(0.80, direction: .higherIsBetter)],
            current: ["f1": .rate(0.77, direction: .higherIsBetter)]
        )
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.regressed])
        XCTAssertTrue(comparison.failed)
    }

    func testDropOfExactlyTheToleranceIsUnchanged() {
        let comparison = compare(
            baseline: ["f1": .rate(0.80, direction: .higherIsBetter)],
            current: ["f1": .rate(0.78, direction: .higherIsBetter)]
        )
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.unchanged])
        XCTAssertFalse(comparison.failed)
    }

    func testRiseOfALowerIsBetterRateRegresses() {
        let comparison = compare(
            baseline: ["hidden": .rate(0.01, direction: .lowerIsBetter)],
            current: ["hidden": .rate(0.05, direction: .lowerIsBetter)]
        )
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.regressed])
    }

    func testGainBeyondToleranceIsAnImprovement() {
        let comparison = compare(
            baseline: ["f1": .rate(0.50, direction: .higherIsBetter)],
            current: ["f1": .rate(0.60, direction: .higherIsBetter)]
        )
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.improved])
        XCTAssertFalse(comparison.failed)
    }

    func testRelativeGateComparesTheShareOfTheBaseline() {
        let worse = compare(
            baseline: ["ops": .relative(10, direction: .lowerIsBetter)],
            current: ["ops": .relative(10.3, direction: .lowerIsBetter)]
        )
        XCTAssertEqual(worse.verdicts.map(\.outcome), [.regressed])
        let close = compare(
            baseline: ["ops": .relative(10, direction: .lowerIsBetter)],
            current: ["ops": .relative(10.1, direction: .lowerIsBetter)]
        )
        XCTAssertEqual(close.verdicts.map(\.outcome), [.unchanged])
    }

    func testMissingMetricOrDatasetFails() {
        let missingMetric = compare(
            baseline: ["f1": .rate(0.8, direction: .higherIsBetter)],
            current: [:]
        )
        XCTAssertEqual(missingMetric.verdicts.map(\.outcome), [.missing])
        XCTAssertTrue(missingMetric.failed)

        let baseline = results(["core": ["f1": .rate(0.8, direction: .higherIsBetter)]])
        let skipped = BenchResults(datasets: [
            "core": DatasetResult(status: .skipped, message: "not fetched", metrics: [:], counts: [:])
        ])
        let comparison = BenchComparator.compare(baseline: baseline, current: skipped, tolerance: 0.02)
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.missing])
    }

    func testLimitFailsEvenWithoutABaselineMetric() {
        let comparison = compare(
            baseline: [:],
            current: ["hidden": .rate(0.03, direction: .lowerIsBetter, limit: 0.02)]
        )
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.limitExceeded])
        XCTAssertTrue(comparison.failed)
    }

    func testInformationalAndNewMetricsNeverFail() {
        let comparison = compare(
            baseline: ["ms": .informational(10, direction: .lowerIsBetter)],
            current: [
                "ms": .informational(100, direction: .lowerIsBetter),
                "recall": .rate(0.1, direction: .higherIsBetter)
            ]
        )
        XCTAssertEqual(comparison.verdicts.map(\.outcome), [.informational, .new])
        XCTAssertFalse(comparison.failed)
    }

    func testVerdictsAreSortedByDatasetThenMetric() {
        let baseline = results([
            "zeta": ["b": .rate(0.5, direction: .higherIsBetter), "a": .rate(0.5, direction: .higherIsBetter)],
            "alpha": ["c": .rate(0.5, direction: .higherIsBetter)]
        ])
        let comparison = BenchComparator.compare(baseline: baseline, current: baseline, tolerance: 0.02)
        XCTAssertEqual(comparison.verdicts.map { "\($0.dataset).\($0.metric)" }, ["alpha.c", "zeta.a", "zeta.b"])
        XCTAssertTrue(comparison.report().contains("zeta"))
    }

    func testResultsEncodeWithSortedKeysAndRoundTrip() throws {
        let original = results(["core": ["f1": .rate(0.8, direction: .higherIsBetter, summary: "F1")]])
        let data = try original.encoded()
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.hasSuffix("\n"))
        let datasets = try XCTUnwrap(text.range(of: "\"datasets\""))
        let schema = try XCTUnwrap(text.range(of: "\"schemaVersion\""))
        XCTAssertLessThan(datasets.lowerBound, schema.lowerBound)
        XCTAssertEqual(try BenchResults.decode(from: data), original)
    }

    private func compare(baseline: [String: BenchMetric], current: [String: BenchMetric]) -> BenchComparison {
        BenchComparator.compare(
            baseline: results(["set": baseline]),
            current: results(["set": current]),
            tolerance: 0.02
        )
    }

    private func results(_ metrics: [String: [String: BenchMetric]]) -> BenchResults {
        BenchResults(datasets: metrics.mapValues {
            DatasetResult(status: .completed, message: nil, metrics: $0, counts: [:])
        })
    }
}
