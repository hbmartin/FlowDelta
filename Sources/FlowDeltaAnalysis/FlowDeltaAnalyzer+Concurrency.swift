import FlowDeltaCore
import Foundation

public extension FlowDeltaAnalyzer {
    /// Analyzes `comparison` like `analyze`, running up to `maximumConcurrency` file parses or function deltas at
    /// once and building the call graph while the deltas build. Results merge in input order, so the report encodes
    /// byte for byte like the serial one. The work runs on threads with stacks deep enough for any file within
    /// `AnalysisLimits.maximumSyntaxDepth`, whatever thread calls.
    ///
    /// Without `swiftExtensionScopes`, the analysis has no compiler-resolved Swift extension bindings. Cancelling
    /// the calling task cancels the running work and throws `CancellationError`.
    func analyzeConcurrently(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits = .default,
        swiftExtensionScopes: SwiftExtensionScopeContext? = nil,
        maximumConcurrency: Int = ProcessInfo.processInfo.activeProcessorCount
    ) async throws -> RevisionFlowDeltaReport {
        try await analyzeConcurrently(
            comparison,
            limits: limits,
            swiftExtensionScopes: swiftExtensionScopes,
            maximumConcurrency: maximumConcurrency,
            emit: { _ in }
        )
    }

    /// Analyzes `comparison` concurrently, like `analyzeConcurrently`, and streams each stage's results as they
    /// are ready, ending with `.finished` and the report. The stream throws the analysis's error, if any.
    /// Cancelling the consumer, or dropping the stream, cancels the analysis.
    func analysisEvents(
        for comparison: RevisionComparison,
        limits: AnalysisLimits = .default,
        swiftExtensionScopes: SwiftExtensionScopeContext? = nil,
        maximumConcurrency: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> AsyncThrowingStream<FlowDeltaAnalysisEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: FlowDeltaAnalysisEvent.self)
        let analysis = Task {
            do {
                let report = try await analyzeConcurrently(
                    comparison,
                    limits: limits,
                    swiftExtensionScopes: swiftExtensionScopes,
                    maximumConcurrency: maximumConcurrency,
                    emit: { continuation.yield($0) }
                )
                continuation.yield(.finished(report))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in analysis.cancel() }
        return stream
    }
}

extension FlowDeltaAnalyzer {
    /// Runs the pipeline's stages with bounded concurrency and passes each stage's results to `emit` in stage
    /// order, from one task at a time.
    ///
    /// The stages, and every task they start, run on `DeepStackExecutor.shared`, whose threads' stacks hold the
    /// recursive syntax passes over a file nested up to `AnalysisLimits.maximumSyntaxDepth`, as the 512 KB stacks of
    /// Swift concurrency's own threads do not.
    func analyzeConcurrently(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits,
        swiftExtensionScopes: SwiftExtensionScopeContext?,
        maximumConcurrency: Int,
        emit: @escaping @Sendable (FlowDeltaAnalysisEvent) -> Void
    ) async throws -> RevisionFlowDeltaReport {
        try await withTaskExecutorPreference(DeepStackExecutor.readyShared()) {
            try await analyzeOnPreferredExecutor(
                comparison,
                limits: limits,
                swiftExtensionScopes: swiftExtensionScopes,
                maximumConcurrency: maximumConcurrency,
                emit: emit
            )
        }
    }

    /// The work of `analyzeConcurrently`, on whichever executor the calling task prefers.
    private func analyzeOnPreferredExecutor(
        _ comparison: RevisionComparison,
        limits: AnalysisLimits,
        swiftExtensionScopes: SwiftExtensionScopeContext?,
        maximumConcurrency: Int,
        emit: @escaping @Sendable (FlowDeltaAnalysisEvent) -> Void
    ) async throws -> RevisionFlowDeltaReport {
        let pipeline = pipeline(for: comparison, limits: limits, swiftExtensionScopes: swiftExtensionScopes)
        let width = max(1, maximumConcurrency)
        try Task.checkCancellation()
        let distinct = pipeline.distinctFiles(of: comparison)
        emit(.started(fileCount: distinct.count))

        let sides = distinct.flatMap { [$0.comparison.old, $0.comparison.new] }
        let parsed = try await orderedConcurrentMap(sides, maximumConcurrency: width) { try pipeline.parse($0) }
        let files = distinct.enumerated().map { index, file in
            ParsedFile(
                comparison: file.comparison,
                old: parsed[2 * index],
                new: parsed[2 * index + 1],
                ignoredRepeats: file.ignoredRepeats
            )
        }
        let revision = try pipeline.triage(comparison, files: files)
        for (file, changes) in zip(revision.files, revision.fileChanges) {
            emit(.fileTriaged(path: file.comparison.path, changes: changes))
        }

        async let callGraph = pipeline.callGraph(for: revision)
        let flows = try await orderedConcurrentMap(
            revision.flowRequests,
            maximumConcurrency: width,
            receive: { flow in
                if let delta = flow.delta {
                    emit(.functionDelta(delta))
                }
            },
            transform: { try pipeline.flow(for: $0, in: revision) }
        )
        let graph = try await callGraph
        emit(.callGraph(graph))

        let report = try pipeline.report(
            revision,
            assembled: pipeline.assemble(revision, flows: flows),
            callGraph: graph
        )
        emit(.concerns(report.concerns ?? []))
        return report
    }
}

/// Transforms `elements` with at most `maximumConcurrency` transforms running at once, and returns the results in
/// element order. `receive` sees each result in element order, as soon as it and every earlier result are ready.
///
/// A transform starts only while the task is not cancelled. The first error cancels the running transforms and is
/// thrown.
private func orderedConcurrentMap<Element: Sendable, Transformed: Sendable>(
    _ elements: [Element],
    maximumConcurrency: Int,
    receive: (Transformed) -> Void = { _ in },
    transform: @escaping @Sendable (Element) throws -> Transformed
) async throws -> [Transformed] {
    try await withThrowingTaskGroup(of: (Int, Transformed).self) { group in
        var results = InOrderResults<Transformed>(count: elements.count)
        for (index, element) in elements.enumerated() {
            if index >= maximumConcurrency, let (finished, result) = try await group.next() {
                results.store(result, at: finished, receive: receive)
            }
            group.addTask {
                try Task.checkCancellation()
                return try (index, transform(element))
            }
        }
        while let (finished, result) = try await group.next() {
            results.store(result, at: finished, receive: receive)
        }
        return results.values.compactMap(\.self)
    }
}

/// Results that arrive in any order and are handed on in index order.
private struct InOrderResults<Value> {
    private(set) var values: [Value?]
    private var delivered = 0

    init(count: Int) {
        values = Array(repeating: nil, count: count)
    }

    /// Stores the result at `index`, then passes every result that is now ready in order to `receive`.
    mutating func store(_ value: Value, at index: Int, receive: (Value) -> Void) {
        values[index] = value
        while delivered < values.count, let ready = values[delivered] {
            receive(ready)
            delivered += 1
        }
    }
}
