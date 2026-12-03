import Foundation

/// The outcomes of a yes-or-no prediction over many cases, where "yes" is the positive class.
public struct BinaryCounts: Codable, Hashable, Sendable {
    public private(set) var truePositives = 0
    public private(set) var falsePositives = 0
    public private(set) var falseNegatives = 0
    public private(set) var trueNegatives = 0

    public init() {}

    public mutating func record(predicted: Bool, actual: Bool) {
        switch (predicted, actual) {
        case (true, true): truePositives += 1
        case (true, false): falsePositives += 1
        case (false, true): falseNegatives += 1
        case (false, false): trueNegatives += 1
        }
    }

    public var total: Int {
        truePositives + falsePositives + falseNegatives + trueNegatives
    }

    /// The share of predicted positives that are positive, or nil when nothing was predicted positive.
    public var precision: Double? {
        Self.ratio(truePositives, truePositives + falsePositives)
    }

    /// The share of actual positives that were predicted, or nil when there are none.
    public var recall: Double? {
        Self.ratio(truePositives, truePositives + falseNegatives)
    }

    /// The harmonic mean of precision and recall, `2TP / (2TP + FP + FN)`. It is 0 when there are positives but
    /// nothing was predicted, as in scikit-learn, and nil only when there are neither positives nor predictions.
    public var f1: Double? {
        Self.ratio(2 * truePositives, 2 * truePositives + falsePositives + falseNegatives)
    }

    public var accuracy: Double? {
        Self.ratio(truePositives + trueNegatives, total)
    }

    private static func ratio(_ numerator: Int, _ denominator: Int) -> Double? {
        denominator == 0 ? nil : Double(numerator) / Double(denominator)
    }
}

/// The adjusted Rand index of two clusterings of the same samples (Hubert and Arabie, 1985), computed from pair
/// counts as scikit-learn's `adjusted_rand_score` does: 1 for identical partitions, about 0 for chance agreement.
public enum AdjustedRandIndex {
    /// The index, or nil when the label lists differ in length or hold fewer than two samples.
    public static func score<Truth: Hashable, Predicted: Hashable>(
        truth: [Truth],
        predicted: [Predicted]
    ) -> Double? {
        guard truth.count == predicted.count, truth.count >= 2 else { return nil }
        var cells: [Pair<Truth, Predicted>: Double] = [:]
        var truthSizes: [Truth: Double] = [:]
        var predictedSizes: [Predicted: Double] = [:]
        for (label, cluster) in zip(truth, predicted) {
            cells[Pair(first: label, second: cluster), default: 0] += 1
            truthSizes[label, default: 0] += 1
            predictedSizes[cluster, default: 0] += 1
        }
        // Sums of squares are order independent, so dictionary order does not change the result.
        let count = Double(truth.count)
        let sumSquares = cells.values.reduce(0) { $0 + $1 * $1 }
        let falsePositives = predictedSizes.values.reduce(0) { $0 + $1 * $1 } - sumSquares
        let falseNegatives = truthSizes.values.reduce(0) { $0 + $1 * $1 } - sumSquares
        let truePositives = sumSquares - count
        let trueNegatives = count * count - falsePositives - falseNegatives - sumSquares
        if falsePositives == 0, falseNegatives == 0 {
            return 1
        }
        let numerator = 2 * (truePositives * trueNegatives - falseNegatives * falsePositives)
        let denominator = (truePositives + falseNegatives) * (falseNegatives + trueNegatives)
            + (truePositives + falsePositives) * (falsePositives + trueNegatives)
        return denominator == 0 ? 0 : numerator / denominator
    }

    private struct Pair<First: Hashable, Second: Hashable>: Hashable {
        let first: First
        let second: Second
    }
}

/// The spread of a list of measurements.
public struct DistributionSummary: Codable, Hashable, Sendable {
    public let count: Int
    public let mean: Double
    public let median: Double
    /// The nearest-rank 95th percentile.
    public let percentile95: Double
    public let maximum: Double

    /// Summarizes `values`, or returns nil when there are none.
    public init?(_ values: [Double]) {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        count = sorted.count
        mean = sorted.reduce(0, +) / Double(sorted.count)
        let middle = sorted.count / 2
        median = sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        let rank = Int((0.95 * Double(sorted.count)).rounded(.up))
        percentile95 = sorted[min(max(rank, 1), sorted.count) - 1]
        maximum = sorted[sorted.count - 1]
    }
}
