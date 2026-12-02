@testable import FlowDeltaAnalysis
import XCTest

extension FlowDeltaAnalyzerTests {
    func testCancellationAfterGroupingDoesNotReturnAnAnalyzedReport() async throws {
        let comparison = addedFunctionComparison()
        let analyzer = FlowDeltaAnalyzer { report in
            let concerns = try HeuristicConcernGrouper().regroupedConcerns(for: report)
            XCTAssertFalse(concerns.isEmpty)
            withUnsafeCurrentTask { $0?.cancel() }
            return concerns
        }
        let analysis = Task { try analyzer.analyze(comparison) }
        do {
            _ = try await analysis.value
            XCTFail("Expected analysis to throw before returning the grouped report")
        } catch is CancellationError {}
    }
}
