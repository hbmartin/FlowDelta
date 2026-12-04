@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import XCTest

/// The synchronous entry points run on a deep stack of their own, so input nested as deep as the limit allows
/// analyzes even when they are called on a thread with a 512 KB stack.
final class SynchronousDeepStackTests: XCTestCase {
    func testRevisionAnalysesAtTheLimitSucceedOnASmallStack() throws {
        for language in NestedCallSource.languages {
            let comparison = try NestedCallSource.comparison(
                language,
                nesting: NestedCallSource.deepestNesting(language)
            )
            let scopes = SwiftExtensionScopeContext(targetRevision: comparison.target, bindings: [])

            let report = try DeepNesting.onSmallStack { try FlowDeltaAnalyzer().analyze(comparison) }
            let scoped = try DeepNesting.onSmallStack {
                try FlowDeltaAnalyzer().analyze(comparison, swiftExtensionScopes: scopes)
            }

            for result in [report, scoped] {
                XCTAssertTrue(result.diagnostics.isEmpty, "\(language): \(result.diagnostics)")
                let names = result.functionDeltas.compactMap(\.entityChange.new?.name).sorted()
                XCTAssertEqual(names, ["g", "other"], "\(language)")
            }
        }
    }

    func testFileAnalysesAtTheLimitSucceedOnASmallStack() throws {
        for language in NestedCallSource.languages {
            let snapshot = try NestedCallSource.snapshot(
                language,
                nesting: NestedCallSource.deepestNesting(language)
            )

            let analysis = try DeepNesting.onSmallStack { try SourceAnalyzer().analyze(snapshot) }

            XCTAssertEqual(analysis.entities.map(\.name), ["f", "g"], "\(language)")
            XCTAssertEqual(analysis.graphs.count, 2, "\(language)")
            XCTAssertTrue(analysis.diagnostics.isEmpty, "\(language): \(analysis.diagnostics)")
            if language == .swift {
                let swift = try DeepNesting.onSmallStack { try SwiftSourceAnalyzer().analyze(snapshot) }
                XCTAssertEqual(swift, analysis)
            }
        }
    }

    func testAConflictPreviewAtTheLimitSucceedsOnASmallStack() throws {
        let comparison = try NestedCallSource.comparison(.swift, nesting: NestedCallSource.deepestNesting(.swift))

        let preview = try DeepNesting.onSmallStack {
            try FlowConflictAnalyzer().preview(left: comparison, right: comparison)
        }

        XCTAssertEqual(preview.base, comparison.base)
        XCTAssertNil(preview.diagnostics)
        XCTAssertFalse(preview.findings.isEmpty)
    }

    func testAFunctionDeltaAtTheLimitBuildsOnASmallStack() throws {
        let nesting = try NestedCallSource.deepestNesting(.swift)
        let old = try SourceAnalyzer().analyze(NestedCallSource.snapshot(.swift, nesting: 0, revision: "base"))
        let new = try SourceAnalyzer().analyze(NestedCallSource.snapshot(.swift, nesting: nesting))
        let oldEntity = try XCTUnwrap(old.entities.first { $0.name == "g" })
        let newEntity = try XCTUnwrap(new.entities.first { $0.name == "g" })
        let change = EntityChange(
            kind: .modified,
            old: oldEntity,
            new: newEntity,
            confidence: MatchConfidence(tier: .exactName, score: 1)
        )

        let delta = try DeepNesting.onSmallStack {
            MatchedFlowDeltaBuilder().build(
                entityChange: change,
                editScript: nil,
                oldGraph: old.graphs[oldEntity.id],
                newGraph: new.graphs[newEntity.id]
            )
        }

        XCTAssertEqual(delta.entityChange, change)
        XCTAssertFalse(delta.nodes.isEmpty)
    }
}
