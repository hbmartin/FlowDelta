import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// Scores noise-filter safety on ChangeGuard's manually annotated Python changes.
///
/// Each labelled change is one function before and after. A change is hidden when FlowDelta, with cosmetic noise
/// hidden, trips no gate condition at all (`FlowDeltaGate` with `.any`): a reviewer who hides noise would see
/// nothing to review. Hiding a semantics-changing change is unsafe, and at most 2% of them may be hidden. Hiding a
/// semantics-preserving change is the filter doing its job, measured as noise recall. A case that fails to analyze
/// counts as the wrong answer, and more than 1% of them fail the run through `analysis.errorRate`.
public struct ChangeGuardAdapter: DatasetAdapter {
    public init() {}

    public func run(_ dataset: DatasetEntry, context: BenchContext) async throws -> DatasetResult {
        let cases = try loadCases(dataset, context: context)
        var recorder = AnalysisRecorder(context: context)
        var hiding = BinaryCounts()
        var hiddenChanging: [String] = []
        let gate = FlowDeltaGate(conditions: [.any])
        let labelled = context.limited(cases.filter { $0.label != nil })
        for item in labelled {
            guard let label = item.label else { continue }
            // A case FlowDelta fails to analyze counts as the wrong answer: a semantics-changing change as hidden,
            // which counts against the safety limit, and a preserving one as shown.
            let hidden = recorder.analyze(item.comparison).map { gate.evaluate($0, noise: .hideCosmetic).isEmpty }
                ?? (label == .changing)
            hiding.record(predicted: hidden, actual: label == .preserving)
            if hidden, label == .changing {
                hiddenChanging.append(item.id)
            }
        }
        if !hiddenChanging.isEmpty {
            context.log("changeguard: hidden semantics-changing cases: \(hiddenChanging.joined(separator: ", "))")
        }

        let changing = labelled.count { $0.label == .changing }
        let preserving = labelled.count { $0.label == .preserving }
        var metrics = recorder.metrics()
        let scoredChanging = hiding.falsePositives + hiding.trueNegatives
        if scoredChanging > 0 {
            metrics["noiseSafety.hiddenChangingRate"] = .rate(
                Double(hiding.falsePositives) / Double(scoredChanging),
                direction: .lowerIsBetter,
                limit: 0.02,
                summary: "share of semantics-changing changes hidden as noise"
            )
        }
        if let recall = hiding.recall {
            metrics["noise.recall"] = .rate(
                recall,
                direction: .higherIsBetter,
                summary: "share of semantics-preserving changes hidden as noise"
            )
        }
        if let precision = hiding.precision {
            metrics["noise.precision"] = .rate(
                precision,
                direction: .higherIsBetter,
                summary: "share of hidden changes that preserve semantics"
            )
        }
        return DatasetResult(
            status: .completed,
            message: nil,
            metrics: metrics,
            counts: [
                "semanticsChanging": changing,
                "semanticsPreserving": preserving,
                "unclear": cases.count { $0.label == nil },
                "hiddenChanging": hiding.falsePositives,
                "hiddenPreserving": hiding.truePositives,
                "analysisErrors": recorder.errors
            ]
        )
    }

    public func samples(_ dataset: DatasetEntry, context: BenchContext, limit: Int) async throws -> [BenchSample] {
        try loadCases(dataset, context: context)
            .filter { $0.label != nil }
            .prefix(limit)
            .map { BenchSample(id: $0.id, comparison: $0.comparison) }
    }

    private func loadCases(_ dataset: DatasetEntry, context: BenchContext) throws -> [ChangeGuardCase] {
        let file = context.layout(for: dataset).artifactDirectory("annotations")
            .appendingPathComponent("annotated_changes.json")
        let entries = try JSONDecoder().decode([ChangeGuardEntry].self, from: Data(contentsOf: file))
        return entries.enumerated().map { index, entry in
            ChangeGuardCase(index: index, entry: entry)
        }
    }
}

/// The fields of one `annotated_changes.json` entry that the benchmark reads.
struct ChangeGuardEntry: Decodable {
    let repo: String
    let sha: String
    let oldFunction: String
    let newFunction: String
    let annotation: String

    enum CodingKeys: String, CodingKey {
        case repo
        case sha
        case oldFunction = "old_function"
        case newFunction = "new_function"
        case annotation
    }
}

struct ChangeGuardCase {
    enum Label {
        case changing
        case preserving
    }

    let id: String
    /// Nil for changes annotated `unclear`, which are not scored.
    let label: Label?
    let comparison: RevisionComparison

    init(index: Int, entry: ChangeGuardEntry) {
        id = "\(entry.repo)-\(entry.sha.prefix(12))-\(index)"
        switch entry.annotation {
        case "semantics_changing": label = .changing
        case "semantics_preserving": label = .preserving
        default: label = nil
        }
        comparison = .single(
            path: "\(entry.repo)/\(id).py",
            language: .python,
            old: entry.oldFunction,
            new: entry.newFunction
        )
    }
}
