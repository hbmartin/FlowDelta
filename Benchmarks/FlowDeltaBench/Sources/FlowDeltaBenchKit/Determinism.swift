import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// Whether separate processes produce byte-identical FlowDelta JSON for the same samples.
///
/// Swift randomizes `Hasher` per process, so dictionary and set order differs between processes; only separate
/// processes can catch output that depends on it.
public enum DeterminismCheck {
    /// The SHA-256 of FlowDelta's JSON export of each sample's analysis, by sample ID.
    public static func digests(of samples: [BenchSample], limits: AnalysisLimits) throws -> [String: String] {
        var digests: [String: String] = [:]
        for sample in samples {
            let report = try FlowDeltaAnalyzer().analyze(sample.comparison, limits: limits)
            digests[sample.id] = try SHA256Hex.digest(of: FlowDeltaReportExporter().json(report))
        }
        return digests
    }

    /// Runs `executable digest <arguments>` `runs` times, each in its own process, and compares the digests.
    public static func run(executable: URL, arguments: [String], runs: Int) throws -> DeterminismReport {
        var results: [[String: String]] = []
        for _ in 0 ..< max(runs, 2) {
            let result = try ProcessRunner.run(executable, ["digest"] + arguments)
            guard result.status == 0 else {
                throw FetchError.toolFailed(
                    tool: executable.lastPathComponent,
                    status: result.status,
                    message: result.standardErrorText
                )
            }
            try results.append(JSONDecoder().decode([String: String].self, from: result.standardOutput))
        }
        return compare(results)
    }

    /// The samples whose digest differs between runs or is missing from some run.
    public static func compare(_ runs: [[String: String]]) -> DeterminismReport {
        let ids = Set(runs.flatMap(\.keys)).sorted()
        let differing = ids.filter { id in
            Set(runs.map { $0[id] ?? "missing" }).count > 1
        }
        return DeterminismReport(runs: runs.count, samples: ids.count, differing: differing)
    }

    /// The digests as sorted JSON, the format `digest` prints.
    public static func encode(_ digests: [String: String]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(digests)
    }
}

public struct DeterminismReport: Hashable, Sendable {
    public let runs: Int
    public let samples: Int
    /// The IDs of samples whose digests differ, sorted.
    public let differing: [String]

    public var isDeterministic: Bool {
        differing.isEmpty
    }

    public func summary() -> String {
        if isDeterministic {
            return "Deterministic: \(samples) sample(s) produced identical JSON in \(runs) processes.\n"
        }
        return "NOT deterministic: \(differing.count) of \(samples) sample(s) differ across \(runs) processes:\n"
            + differing.map { "  \($0)\n" }.joined()
    }
}
