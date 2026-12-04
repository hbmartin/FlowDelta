@testable import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

final class ConcurrentAnalysisCancellationTests: XCTestCase {
    private let base = RevisionIdentity("base")
    private let target = RevisionIdentity("target")

    private func comparison(functions count: Int) -> RevisionComparison {
        let old = (0 ..< count).map { "func step\($0)(_ value: Int) -> Int {\n    value + \($0)\n}\n" }
        let new = (0 ..< count).map { "func step\($0)(_ value: Int) -> Int {\n    step\($0 + 1)(value) * 2\n}\n" }
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(
                path: "Steps.swift",
                revision: base,
                language: .swift,
                text: old.joined(separator: "\n")
            ),
            new: SourceSnapshot(
                path: "Steps.swift",
                revision: target,
                language: .swift,
                text: new.joined(separator: "\n")
            )
        )])
    }

    /// Waits until the running task is cancelled or `seconds` pass.
    private static func waitForCancellation(upTo seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !Task.isCancelled, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    func testCancellingDuringTheDeltasStopsASlowCallGraph() async {
        let deltaStarted = expectation(description: "a function delta started")
        deltaStarted.assertForOverFulfill = false
        var stages = AnalysisStages()
        let buildFlow = stages.buildFlow
        stages.buildFlow = { entity, language, limits in
            deltaStarted.fulfill()
            Self.waitForCancellation(upTo: 60)
            return try buildFlow(entity, language, limits)
        }
        stages.buildCallGraph = { files, imports in
            // A call graph that takes a minute unless it is cancelled, as `CallGraphBuilder` checks per change.
            Self.waitForCancellation(upTo: 60)
            return CallGraphBuilder().build(files: files, pythonImports: imports)
        }
        let analyzer = FlowDeltaAnalyzer(stages: stages)
        let comparison = comparison(functions: 2)
        let analysis = Task { try await analyzer.analyzeConcurrently(comparison, maximumConcurrency: 1) }
        await fulfillment(of: [deltaStarted], timeout: 60)

        let cancelled = Date()
        analysis.cancel()
        let result = await analysis.result

        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 20)
        guard case let .failure(error) = result else {
            return XCTFail("Expected the cancelled analysis to throw")
        }
        XCTAssertTrue(error is CancellationError, "\(error)")
    }

    func testCallGraphBuildStopsWhenCancelled() async throws {
        let changes = try FlowDeltaAnalyzer().analyze(comparison(functions: 40)).entityChanges
        XCTAssertEqual(CallGraphBuilder().build(from: changes).nodes.count { !$0.external }, 40)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return CallGraphBuilder().build(from: changes)
        }
        let graph = await cancelled.value

        XCTAssertEqual(graph, CallGraph(nodes: [], edges: []))
    }

    func testRepeatedFileComparisonStreamsEachDeltaOnce() async throws {
        let file = try XCTUnwrap(comparison(functions: 3).files.first)
        let repeated = RevisionComparison(base: base, target: target, files: [file, file])
        var events: [FlowDeltaAnalysisEvent] = []
        for try await event in FlowDeltaAnalyzer().analysisEvents(for: repeated, maximumConcurrency: 2) {
            events.append(event)
        }
        let serial = try FlowDeltaAnalyzer().analyze(repeated)

        XCTAssertEqual(events.map(Self.stageName(of:)), [
            "started", "fileTriaged", "functionDelta", "functionDelta", "functionDelta", "callGraph", "concerns",
            "finished"
        ])
        XCTAssertEqual(events.first, .started(fileCount: 1))
        XCTAssertEqual(serial.functionDeltas.count, 3)
        XCTAssertEqual(events.last, .finished(serial))
    }

    private static func stageName(of event: FlowDeltaAnalysisEvent) -> String {
        switch event {
        case .started: "started"
        case .fileTriaged: "fileTriaged"
        case .functionDelta: "functionDelta"
        case .callGraph: "callGraph"
        case .concerns: "concerns"
        case .finished: "finished"
        }
    }
}
