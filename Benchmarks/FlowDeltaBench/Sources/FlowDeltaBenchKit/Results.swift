import FlowDeltaCore
import Foundation

/// One measured number and how `compare` judges a change in it.
public struct BenchMetric: Codable, Hashable, Sendable {
    public enum Direction: String, Codable, Hashable, Sendable {
        case higherIsBetter
        case lowerIsBetter
    }

    /// How a change from the baseline is measured against the tolerance.
    public enum Gate: String, Codable, Hashable, Sendable {
        /// The difference itself, for rates between 0 and 1.
        case absolute
        /// The difference as a share of the baseline, for counts and sizes.
        case relative
        /// Never gated, for wall times and other measurements that vary between machines.
        case none
    }

    public let value: Double
    public let direction: Direction
    public let gate: Gate
    /// A bound the value must respect whatever the baseline says: a maximum when lower is better, otherwise a
    /// minimum.
    public let limit: Double?
    /// What the number measures, in a few words.
    public let summary: String?

    public init(value: Double, direction: Direction, gate: Gate, limit: Double? = nil, summary: String? = nil) {
        self.value = value
        self.direction = direction
        self.gate = gate
        self.limit = limit
        self.summary = summary
    }

    /// A rate between 0 and 1, gated on its absolute change.
    public static func rate(
        _ value: Double,
        direction: Direction,
        limit: Double? = nil,
        summary: String? = nil
    ) -> BenchMetric {
        BenchMetric(value: value, direction: direction, gate: .absolute, limit: limit, summary: summary)
    }

    /// A deterministic size, gated on its change relative to the baseline.
    public static func relative(_ value: Double, direction: Direction, summary: String? = nil) -> BenchMetric {
        BenchMetric(value: value, direction: direction, gate: .relative, summary: summary)
    }

    /// A measurement that is reported but never gated.
    public static func informational(_ value: Double, direction: Direction, summary: String? = nil) -> BenchMetric {
        BenchMetric(value: value, direction: direction, gate: .none, summary: summary)
    }

    /// Whether the value breaks its limit.
    public var exceedsLimit: Bool {
        guard let limit else { return false }
        switch direction {
        case .higherIsBetter: return value < limit - BenchComparator.epsilon
        case .lowerIsBetter: return value > limit + BenchComparator.epsilon
        }
    }
}

/// What `run` measured on one dataset.
public struct DatasetResult: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable {
        case completed
        /// The dataset was not run: it is a stub, was not fetched, or does not apply here.
        case skipped
        /// Running the dataset threw.
        case failed
    }

    public let status: Status
    /// Why the dataset was skipped or failed, or a note about a completed run.
    public let message: String?
    public let metrics: [String: BenchMetric]
    /// How many cases each part of the dataset had, such as queries evaluated or cases that failed to analyze.
    public let counts: [String: Int]

    public init(status: Status, message: String?, metrics: [String: BenchMetric], counts: [String: Int]) {
        self.status = status
        self.message = message
        self.metrics = metrics
        self.counts = counts
    }

    public static func skipped(_ message: String) -> DatasetResult {
        DatasetResult(status: .skipped, message: message, metrics: [:], counts: [:])
    }
}

/// The results file `run` writes and `compare` reads.
public struct BenchResults: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    /// The FlowDelta version that produced the results.
    public let flowDeltaVersion: String
    public let datasets: [String: DatasetResult]

    public init(
        datasets: [String: DatasetResult],
        flowDeltaVersion: String = FlowDeltaVersion.current,
        schemaVersion: Int = BenchResults.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.flowDeltaVersion = flowDeltaVersion
        self.datasets = datasets
    }

    /// Pretty JSON with sorted keys and a final newline, so equal results are equal files.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public static func decode(from data: Data) throws -> BenchResults {
        try JSONDecoder().decode(BenchResults.self, from: data)
    }
}
