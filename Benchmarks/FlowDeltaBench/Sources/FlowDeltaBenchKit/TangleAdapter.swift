import FlowDeltaCore
import FlowDeltaGit
import Foundation

/// Scores concern grouping on synthetic tangles of this repository's atomic commits.
///
/// A tangle combines commits that modify disjoint files: each file is compared between its own commit's parent and
/// the commit, and all of them form one revision comparison. Every changed entity's true group is the commit it
/// came from, and its predicted group is the FlowDelta concern that holds it. The score is the adjusted Rand index
/// of the two groupings, averaged over the tangles.
public struct TangleAdapter: DatasetAdapter {
    public init() {}

    /// Fails the dataset when the repository lacks a commit, as a shallow clone does: the commits are pinned on
    /// main, so a missing one means the clone, not the dataset, is incomplete.
    public func run(_ dataset: DatasetEntry, context: BenchContext) async throws -> DatasetResult {
        do {
            return try await score(context.limited(dataset.tangles ?? []), context: context)
        } catch let error as TangleError {
            return DatasetResult(status: .failed, message: error.description, metrics: [:], counts: [:])
        }
    }

    private func score(_ tangles: [[String]], context: BenchContext) async throws -> DatasetResult {
        var recorder = AnalysisRecorder(context: context)
        var scores: [Double] = []
        var flagged = 0
        var overlapping = 0
        var entities = 0
        for commits in tangles {
            guard let tangle = try await tangle(commits, context: context) else {
                overlapping += 1
                continue
            }
            guard let report = recorder.analyze(tangle.comparison) else { continue }
            let labels = Self.labels(in: report, owners: tangle.owners)
            entities += labels.truth.count
            guard let score = AdjustedRandIndex.score(truth: labels.truth, predicted: labels.predicted) else {
                continue
            }
            scores.append(score)
            if report.isTangled {
                flagged += 1
            }
        }
        var metrics = recorder.metrics()
        if let mean = DistributionSummary(scores)?.mean {
            metrics["concerns.meanARI"] = .rate(
                mean,
                direction: .higherIsBetter,
                summary: "mean adjusted Rand index of concerns against source commits"
            )
            metrics["concerns.tangledShare"] = .informational(
                Double(flagged) / Double(scores.count),
                direction: .higherIsBetter,
                summary: "share of scored tangles with two or more behavioral concerns"
            )
        }
        return DatasetResult(
            status: .completed,
            message: nil,
            metrics: metrics,
            counts: [
                "tangles": tangles.count,
                "scoredTangles": scores.count,
                "overlappingTangles": overlapping,
                "changedEntities": entities,
                "analysisErrors": recorder.errors
            ]
        )
    }

    public func samples(_ dataset: DatasetEntry, context: BenchContext, limit: Int) async throws -> [BenchSample] {
        var samples: [BenchSample] = []
        for commits in (dataset.tangles ?? []).prefix(limit) {
            if let tangle = try await tangle(commits, context: context) {
                samples.append(BenchSample(
                    id: commits.map { String($0.prefix(10)) }.joined(separator: "+"),
                    comparison: tangle.comparison
                ))
            }
        }
        return samples
    }

    /// The combined comparison of `commits`, with the index of the commit that owns each path, or nil when two of
    /// the commits change the same path.
    func tangle(_ commits: [String], context: BenchContext) async throws -> Tangle? {
        guard let repository = context.repositoryRoot else {
            throw TangleError.missingCommit("(no repository)", repository: "")
        }
        let provider = GitCLIRevisionProvider(executableURL: ProcessRunner.locate("git")
            ?? URL(fileURLWithPath: "/usr/bin/git"))
        let base = RevisionIdentity("tangle-base")
        let target = RevisionIdentity("tangle-target")
        var files: [FileComparison] = []
        var owners: [String: Int] = [:]
        for (index, commit) in commits.enumerated() {
            let comparison: RevisionComparison
            do {
                comparison = try await provider.comparison(
                    repositoryURL: repository,
                    base: "\(commit)^",
                    target: commit,
                    limits: context.limits
                )
            } catch {
                throw TangleError.missingCommit(commit, repository: repository.path)
            }
            for file in comparison.files {
                let paths = Set([file.old?.path, file.new?.path].compactMap(\.self))
                guard paths.allSatisfy({ owners[$0] == nil }) else { return nil }
                paths.forEach { owners[$0] = index }
                files.append(FileComparison(
                    old: file.old.map { SourceSnapshot(
                        path: $0.path,
                        revision: base,
                        language: $0.language,
                        text: $0.text
                    ) },
                    new: file.new.map {
                        SourceSnapshot(path: $0.path, revision: target, language: $0.language, text: $0.text)
                    },
                    unifiedDiff: file.unifiedDiff
                ))
            }
        }
        return Tangle(
            comparison: RevisionComparison(base: base, target: target, files: files.sorted { $0.path < $1.path }),
            owners: owners
        )
    }

    /// Each changed entity's source commit and FlowDelta concern, in report order.
    static func labels(
        in report: RevisionFlowDeltaReport,
        owners: [String: Int]
    ) -> (truth: [Int], predicted: [String]) {
        var truth: [Int] = []
        var predicted: [String] = []
        for file in report.files {
            guard let owner = owners[file.path] else { continue }
            for change in file.entityChanges where change.kind != .unchanged {
                guard let id = change.entityID else { continue }
                truth.append(owner)
                predicted.append(report.concern(containing: change)?.id.rawValue ?? "ungrouped:\(id.rawValue)")
            }
        }
        return (truth, predicted)
    }
}

struct Tangle {
    let comparison: RevisionComparison
    /// The index of the commit that changed each old or new path.
    let owners: [String: Int]
}

enum TangleError: Error, CustomStringConvertible {
    case missingCommit(String, repository: String)

    var description: String {
        switch self {
        case let .missingCommit(commit, repository):
            "commit \(commit) or its parent is not in \(repository); the tangles need a full clone that includes "
                + "origin/main (fetch-depth: 0)"
        }
    }
}
