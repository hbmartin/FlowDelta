@testable import FlowDeltaBenchKit
import XCTest

final class MetricsTests: XCTestCase {
    func testBinaryCountsGivePrecisionRecallAndF1() throws {
        var counts = BinaryCounts()
        counts.record(predicted: true, actual: true)
        counts.record(predicted: true, actual: true)
        counts.record(predicted: true, actual: false)
        counts.record(predicted: false, actual: true)
        counts.record(predicted: false, actual: false)

        XCTAssertEqual(counts.truePositives, 2)
        XCTAssertEqual(counts.falsePositives, 1)
        XCTAssertEqual(counts.falseNegatives, 1)
        XCTAssertEqual(counts.trueNegatives, 1)
        XCTAssertEqual(try XCTUnwrap(counts.precision), 2.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(counts.recall), 2.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(counts.f1), 2.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(counts.accuracy), 3.0 / 5.0, accuracy: 1e-12)
    }

    func testBinaryCountsWithoutPositivesHaveNoPrecisionOrRecall() {
        var counts = BinaryCounts()
        counts.record(predicted: false, actual: false)
        XCTAssertNil(counts.precision)
        XCTAssertNil(counts.recall)
        XCTAssertNil(counts.f1)
    }

    func testF1IsZeroWhenPositivesExistButNothingIsPredicted() {
        var counts = BinaryCounts()
        counts.record(predicted: false, actual: true)
        counts.record(predicted: false, actual: false)
        XCTAssertNil(counts.precision)
        XCTAssertEqual(counts.recall, 0)
        XCTAssertEqual(counts.f1, 0)
    }

    func testAdjustedRandIndexMatchesReferenceValues() throws {
        // Reference values from scikit-learn's adjusted_rand_score documentation.
        XCTAssertEqual(try XCTUnwrap(AdjustedRandIndex.score(truth: [0, 0, 1, 1], predicted: [1, 1, 0, 0])), 1)
        XCTAssertEqual(
            try XCTUnwrap(AdjustedRandIndex.score(truth: [0, 0, 1, 2], predicted: [0, 0, 1, 1])),
            0.5714285714285714,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            try XCTUnwrap(AdjustedRandIndex.score(truth: [0, 0, 1, 1], predicted: [0, 0, 1, 2])),
            0.5714285714285714,
            accuracy: 1e-12
        )
        XCTAssertEqual(try XCTUnwrap(AdjustedRandIndex.score(truth: [0, 0, 0, 0], predicted: [0, 1, 2, 3])), 0)
        XCTAssertEqual(try XCTUnwrap(AdjustedRandIndex.score(truth: [0, 0, 1, 1], predicted: [0, 1, 0, 1])), -0.5)
    }

    func testAdjustedRandIndexAcceptsAnyLabelsAndNeedsTwoSamples() throws {
        XCTAssertEqual(try XCTUnwrap(AdjustedRandIndex.score(truth: ["a", "a", "b"], predicted: ["x", "x", "y"])), 1)
        XCTAssertNil(AdjustedRandIndex.score(truth: ["a"], predicted: ["x"]))
        XCTAssertNil(AdjustedRandIndex.score(truth: ["a", "b"], predicted: ["x"]))
    }

    func testDistributionSummarizesValuesInOrder() throws {
        let summary = try XCTUnwrap(DistributionSummary([5, 1, 3, 2, 4]))
        XCTAssertEqual(summary.count, 5)
        XCTAssertEqual(summary.mean, 3)
        XCTAssertEqual(summary.median, 3)
        XCTAssertEqual(summary.percentile95, 5)
        XCTAssertEqual(summary.maximum, 5)
        XCTAssertNil(DistributionSummary([]))
        XCTAssertEqual(try XCTUnwrap(DistributionSummary([1, 2, 3, 4])).median, 2.5)
    }
}
