import FlowDeltaCore
import FlowDeltaGit
import Foundation

/// Scores FlowDelta's rename, move and parameter-change detection against PyRef's validated oracle.
///
/// Each oracle commit is compared with its first parent in a bare clone of its repository, over its Python files.
/// A matched callable whose name changed is a Rename Method, one whose file changed is a Move Method, and one whose
/// parameter names gained or lost names is an Add, Remove or Change/Rename Parameter. Recall counts the oracle's
/// true positives that FlowDelta reports; precision counts FlowDelta's reports among the rows the oracle validated,
/// true or false, because a report the oracle never validated is neither. Those are counted as unvalidated.
public struct PyRefAdapter: DatasetAdapter {
    public init() {}

    public func run(_ dataset: DatasetEntry, context: BenchContext) async throws -> DatasetResult {
        let oracle = try Self.oracle(dataset, context: context)
        let commits = context.limited(oracle.commits)
        var recorder = AnalysisRecorder(limits: context.limits)
        var overall = BinaryCounts()
        var byKind: [PyRefRefactoring.Kind: BinaryCounts] = [:]
        var analyzed = 0
        var missing = 0
        var unvalidated = 0
        for commit in commits {
            try Task.checkCancellation()
            var detected: Set<PyRefRefactoring.Key> = []
            if let comparison = await Self.comparison(of: commit, dataset: dataset, context: context) {
                if let report = recorder.analyze(comparison) {
                    analyzed += 1
                    detected = Self.refactorings(in: report)
                }
            } else {
                missing += 1
            }
            for key in commit.positives {
                overall.record(predicted: detected.contains(key), actual: true)
                byKind[key.kind, default: BinaryCounts()].record(predicted: detected.contains(key), actual: true)
            }
            for key in commit.negatives.subtracting(commit.positives) {
                overall.record(predicted: detected.contains(key), actual: false)
            }
            unvalidated += detected.subtracting(commit.positives).subtracting(commit.negatives).count
        }
        if missing > 0 {
            context.log("pyref: \(missing) commits are missing from the clones; fetch again")
        }
        return DatasetResult(
            status: .completed,
            message: nil,
            metrics: Self.metrics(overall: overall, byKind: byKind, recorder: recorder),
            counts: [
                "oracleRows": oracle.rows,
                "scoredRows": oracle.scoredRows,
                "unsupportedRows": oracle.unsupportedRows,
                "unparsedRows": oracle.unparsedRows,
                "commits": commits.count,
                "analyzedCommits": analyzed,
                "missingCommits": missing,
                "unvalidatedDetections": unvalidated,
                "analysisErrors": recorder.errors
            ]
        )
    }

    public func samples(_ dataset: DatasetEntry, context: BenchContext, limit: Int) async throws -> [BenchSample] {
        var samples: [BenchSample] = []
        for commit in try Self.oracle(dataset, context: context).commits where samples.count < limit {
            guard let comparison = await Self.comparison(of: commit, dataset: dataset, context: context),
                  let name = Self.repositoryName(of: commit, in: dataset)
            else { continue }
            samples.append(BenchSample(id: "\(name)-\(commit.commit.prefix(10))", comparison: comparison))
        }
        return samples
    }

    static func oracle(_ dataset: DatasetEntry, context: BenchContext) throws -> PyRefOracle {
        let layout = context.layout(for: dataset)
        guard let artifact = dataset.artifacts?.first else {
            throw ManifestError(problems: ["\(dataset.id) has no oracle artifact"])
        }
        let file = layout.artifactDirectory(artifact.name).appendingPathComponent(artifact.storedFileName)
        let data = try Data(contentsOf: file)
        return PyRefOracle(csv: String(bytes: data, encoding: .utf8) ?? "")
    }

    /// The commit's Python files against its first parent, or nil when the commit is not in a clone.
    static func comparison(
        of commit: PyRefOracle.Commit,
        dataset: DatasetEntry,
        context: BenchContext
    ) async -> RevisionComparison? {
        guard let name = repositoryName(of: commit, in: dataset),
              let git = ProcessRunner.locate("git")
        else { return nil }
        let repository = context.layout(for: dataset).repositoryDirectory(name)
        guard let comparison = try? await GitCLIRevisionProvider(executableURL: git).comparison(
            repositoryURL: repository,
            base: "\(commit.commit)^",
            target: commit.commit,
            limits: context.limits
        ) else { return nil }
        return RevisionComparison(
            base: comparison.base,
            target: comparison.target,
            files: comparison.files.filter { $0.path.hasSuffix(".py") }
        )
    }

    /// The manifest's name for the commit's repository, whose clone URL is its web URL with `.git`.
    static func repositoryName(of commit: PyRefOracle.Commit, in dataset: DatasetEntry) -> String? {
        dataset.repositories?.first { repository in
            let url = repository.url.hasSuffix(".git") ? String(repository.url.dropLast(4)) : repository.url
            return url == commit.repository
        }?.name
    }

    /// The refactorings FlowDelta's matched callables show.
    static func refactorings(in report: RevisionFlowDeltaReport) -> Set<PyRefRefactoring.Key> {
        var keys: Set<PyRefRefactoring.Key> = []
        for file in report.files {
            for change in file.entityChanges {
                guard let old = change.old, let new = change.new, old.kind.isCallable, new.kind.isCallable else {
                    continue
                }
                if old.name != new.name {
                    keys.insert(.init(kind: .renameMethod, file: old.path, method: old.name, detail: new.name))
                }
                if old.path != new.path {
                    keys.insert(.init(kind: .moveMethod, file: old.path, method: old.name, detail: new.path))
                }
                guard let before = old.parameterNames.map(Set.init),
                      let after = new.parameterNames.map(Set.init)
                else { continue }
                let added = after.subtracting(before).count
                let removed = before.subtracting(after).count
                let parameterKinds: [PyRefRefactoring.Kind] = [
                    added > 0 && removed > 0 ? .changeParameter : nil,
                    added > removed ? .addParameter : nil,
                    removed > added ? .removeParameter : nil
                ].compactMap(\.self)
                for kind in parameterKinds {
                    keys.insert(.init(kind: kind, file: new.path, method: new.name, detail: nil))
                }
            }
        }
        return keys
    }

    private static func metrics(
        overall: BinaryCounts,
        byKind: [PyRefRefactoring.Kind: BinaryCounts],
        recorder: AnalysisRecorder
    ) -> [String: BenchMetric] {
        var metrics = recorder.metrics()
        if let precision = overall.precision {
            metrics["refactoring.precision"] = .rate(
                precision,
                direction: .higherIsBetter,
                summary: "share of FlowDelta's detections among validated rows that the oracle confirms"
            )
        }
        if let recall = overall.recall {
            metrics["refactoring.recall"] = .rate(
                recall,
                direction: .higherIsBetter,
                summary: "share of the oracle's true positives FlowDelta detects"
            )
        }
        if let f1 = overall.f1 {
            metrics["refactoring.f1"] = .rate(f1, direction: .higherIsBetter)
        }
        for (kind, counts) in byKind {
            if let recall = counts.recall {
                metrics["\(kind.metricName).recall"] = .informational(recall, direction: .higherIsBetter)
            }
        }
        return metrics
    }
}

extension EntityKind {
    /// Functions, methods and the other declarations PyRef calls methods.
    var isCallable: Bool {
        switch self {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration: true
        case .type, .typeExtension, .topLevelBinding: false
        }
    }
}
