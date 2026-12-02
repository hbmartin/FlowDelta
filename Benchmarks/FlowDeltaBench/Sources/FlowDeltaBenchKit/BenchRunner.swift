import Foundation

/// Runs every requested dataset's adapter and collects the results.
public struct BenchRunner: Sendable {
    /// The adapter for each dataset that has one.
    public static let defaultAdapters: [String: any DatasetAdapter] = [
        "changeguard": ChangeGuardAdapter(),
        "core": CoReAdapter(),
        "flowdelta-tangles": TangleAdapter(),
        "pyref": PyRefAdapter()
    ]

    public let manifest: BenchManifest
    public let context: BenchContext
    public let adapters: [String: any DatasetAdapter]

    public init(
        manifest: BenchManifest,
        context: BenchContext,
        adapters: [String: any DatasetAdapter] = BenchRunner.defaultAdapters
    ) {
        self.manifest = manifest
        self.context = context
        self.adapters = adapters
    }

    /// Runs the dataset named `datasetID`, or every dataset. A dataset that cannot run is recorded as skipped, with
    /// the reason, rather than stopping the others.
    public func run(datasetID: String?) async -> BenchResults {
        var results: [String: DatasetResult] = [:]
        let datasets = (try? manifest.datasets(matching: datasetID)) ?? []
        for dataset in datasets {
            context.log("\(dataset.id): running")
            let result = await run(dataset)
            context.log("\(dataset.id): \(result.status.rawValue)\(result.message.map { " - \($0)" } ?? "")")
            results[dataset.id] = result
        }
        return BenchResults(datasets: results)
    }

    /// The comparisons the determinism check analyzes: up to `limit` from each runnable dataset, in manifest order.
    public func samples(datasetID: String?, limit: Int) async throws -> [BenchSample] {
        var samples: [BenchSample] = []
        for dataset in try manifest.datasets(matching: datasetID) where runnableReason(dataset) == nil {
            guard let adapter = adapters[dataset.id] else { continue }
            let found = try await adapter.samples(dataset, context: context, limit: limit)
            samples += found.map { BenchSample(id: "\(dataset.id)/\($0.id)", comparison: $0.comparison) }
        }
        return samples
    }

    private func run(_ dataset: DatasetEntry) async -> DatasetResult {
        if let reason = runnableReason(dataset) {
            return .skipped(reason)
        }
        guard let adapter = adapters[dataset.id] else {
            return .skipped("no adapter scores \(dataset.id) yet")
        }
        do {
            return try await adapter.run(dataset, context: context)
        } catch {
            return DatasetResult(status: .failed, message: "\(error)", metrics: [:], counts: [:])
        }
    }

    /// Why `dataset` cannot run here, or nil when it can.
    private func runnableReason(_ dataset: DatasetEntry) -> String? {
        if dataset.status == .stub {
            return "stub: \(dataset.skipReason ?? "not implemented")"
        }
        switch dataset.kind {
        case .download, .downloadWithRepositories:
            return context.layout(for: dataset).missingReason(for: dataset)
        case .repositoryHistory:
            return context.repositoryRoot == nil ? "no repository to read history from (pass --repository)" : nil
        }
    }
}
