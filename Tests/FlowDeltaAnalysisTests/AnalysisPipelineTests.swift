@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

final class AnalysisPipelineTests: XCTestCase {
    private let base = RevisionIdentity("base")
    private let target = RevisionIdentity("target")

    /// A comparison with one unchanged, one modified, one removed and one added function.
    private func mixedComparison(path: String = "Mixed.swift") -> RevisionComparison {
        let kept = "func kept(_ value: Int) -> Int {\n    if value > 0 { return value }\n    return 0\n}\n"
        let edited = "func edited() -> Int {\n    let total = [1, 2, 3].reduce(0, +)\n    return total * "
        let old = kept + "\n" + edited + "2\n}\n\nfunc retired() {\n    print(0)\n}\n"
        let new = kept + "\n" + edited + "3\n}\n\nfunc introduced() -> String {\n    \"new\"\n}\n"
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: path, revision: base, language: .swift, text: old),
            new: SourceSnapshot(path: path, revision: target, language: .swift, text: new)
        )])
    }

    func testUnchangedCallablesBuildNoFlowGraphs() throws {
        // A flow node limit of zero makes every flow graph the analysis builds report itself.
        let report = try FlowDeltaAnalyzer().analyze(
            mixedComparison(),
            limits: AnalysisLimits(maximumFlowNodesPerFunction: 0)
        )
        let messages = try XCTUnwrap(report.files.first).diagnostics.map(\.message)

        XCTAssertFalse(messages.contains { $0.contains("kept") }, messages.joined(separator: "\n"))
        XCTAssertEqual(messages.count { $0.hasPrefix("Skipped flow graph for edited()") }, 2)
        XCTAssertEqual(messages.count { $0.hasPrefix("Skipped flow graph for retired()") }, 1)
        XCTAssertEqual(messages.count { $0.hasPrefix("Skipped flow graph for introduced()") }, 1)
    }

    func testFlowDiagnosticsKeepTheEagerAnalysisOrder() throws {
        let report = try FlowDeltaAnalyzer().analyze(
            mixedComparison(),
            limits: AnalysisLimits(maximumFlowNodesPerFunction: 0)
        )
        let messages = try XCTUnwrap(report.files.first).diagnostics.map(\.message)

        // Base-side graphs in source order, then target-side graphs, then each change without a graph in triage order.
        XCTAssertEqual(messages.map { $0.prefix { $0 != ":" && $0 != "(" } }, [
            "Skipped flow graph for edited",
            "Skipped flow graph for retired",
            "Skipped flow graph for edited",
            "Skipped flow graph for introduced",
            "No flow graph was available for edited",
            "No flow graph was available for introduced",
            "No flow graph was available for retired"
        ])
    }

    func testLazyGraphsEqualTheSourceAnalyzerGraphs() throws {
        let comparison = mixedComparison()
        let report = try FlowDeltaAnalyzer().analyze(comparison)
        let file = try XCTUnwrap(comparison.files.first)
        let old = try SourceAnalyzer().analyze(XCTUnwrap(file.old))
        let new = try SourceAnalyzer().analyze(XCTUnwrap(file.new))

        XCTAssertEqual(report.functionDeltas.count, 3)
        for function in report.functionDeltas {
            XCTAssertEqual(function.oldGraph, function.entityChange.old.flatMap { old.graphs[$0.id] })
            XCTAssertEqual(function.newGraph, function.entityChange.new.flatMap { new.graphs[$0.id] })
        }
    }

    func testEntityOverTheSyntaxNodeLimitGetsNoFunctionDelta() throws {
        let comparison = mixedComparison()
        let file = try XCTUnwrap(comparison.files.first)
        let entities = try SourceAnalyzer().analyze(XCTUnwrap(file.old)).entities
            + SourceAnalyzer().analyze(XCTUnwrap(file.new)).entities
        let editedSize = try XCTUnwrap(entities.first { $0.name == "edited" }).body.descendants.count
        let largerSizes = entities.filter { $0.name != "edited" && $0.name != "kept" }.map(\.body.descendants.count)
        // `retired` and `introduced` are smaller than `edited`, so this limit stops only `edited`.
        XCTAssertTrue(largerSizes.allSatisfy { $0 < editedSize }, "\(largerSizes) vs \(editedSize)")

        let report = try FlowDeltaAnalyzer().analyze(
            comparison,
            limits: AnalysisLimits(maximumSyntaxNodesPerEntity: editedSize - 1)
        )
        let delta = try XCTUnwrap(report.files.first)

        XCTAssertEqual(delta.functionDeltas.map(\.displayName).sorted(), ["introduced()", "retired()"])
        XCTAssertEqual(delta.entityChanges.first { $0.new?.name == "edited" }?.kind, .modified)
        let diagnostic = try XCTUnwrap(delta.diagnostics.first { $0.code == .resourceLimit })
        XCTAssertEqual(delta.diagnostics, [diagnostic])
        XCTAssertEqual(diagnostic.severity, .warning)
        XCTAssertEqual(diagnostic.path, "Mixed.swift")
        XCTAssertEqual(diagnostic.range, delta.entityChanges.first { $0.new?.name == "edited" }?.new?.range)
        XCTAssertEqual(
            diagnostic.message,
            "Skipped flow delta for edited(): \(editedSize) body syntax nodes exceed the limit of \(editedSize - 1)."
        )
        XCTAssertTrue(report.diagnostics.isEmpty)
    }

    func testDefaultSyntaxNodeLimitKeepsEveryDelta() throws {
        let report = try FlowDeltaAnalyzer().analyze(mixedComparison())

        XCTAssertEqual(report.functionDeltas.count, 3)
        XCTAssertTrue(report.files.allSatisfy(\.diagnostics.isEmpty))
    }

    func testChangesJoinTheFileTheyEndUpIn() throws {
        let moved = "func relocated(_ value: Int) -> Int {\n    value * 2\n}\n"
        let comparison = RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: "A.swift", revision: base, language: .swift, text: moved),
                new: nil
            ),
            FileComparison(
                old: nil,
                new: SourceSnapshot(path: "B.swift", revision: target, language: .swift, text: moved)
            ),
            FileComparison(
                old: SourceSnapshot(path: "C.swift", revision: base, language: .swift, text: "func gone() {}\n"),
                new: SourceSnapshot(path: "C.swift", revision: target, language: .swift, text: "")
            )
        ])
        let report = try FlowDeltaAnalyzer().analyze(comparison)

        XCTAssertEqual(report.files.map(\.path), ["A.swift", "B.swift", "C.swift"])
        XCTAssertEqual(report.files.map { $0.entityChanges.map(\.kind) }, [[], [.moved], [.removed]])
    }

    private struct InjectedFailure: Error, CustomStringConvertible {
        var description: String {
            "injected failure"
        }
    }

    func testFlowFailureBecomesTheChangesErrorDiagnostic() async throws {
        var stages = AnalysisStages()
        let buildFlow = stages.buildFlow
        stages.buildFlow = { entity, language, limits in
            guard entity.name != "edited" else { throw InjectedFailure() }
            return try buildFlow(entity, language, limits)
        }
        let analyzer = FlowDeltaAnalyzer(stages: stages)
        let report = try analyzer.analyze(mixedComparison())
        let file = try XCTUnwrap(report.files.first)

        XCTAssertEqual(file.functionDeltas.map(\.displayName).sorted(), ["introduced()", "retired()"])
        let diagnostic = try XCTUnwrap(file.diagnostics.first)
        XCTAssertEqual(file.diagnostics, [diagnostic])
        XCTAssertEqual(diagnostic.severity, .error)
        XCTAssertEqual(diagnostic.code, .internalInvariant)
        XCTAssertEqual(diagnostic.message, "Could not build the flow of edited(): injected failure.")
        XCTAssertEqual(diagnostic.path, "Mixed.swift")
        XCTAssertEqual(diagnostic.range, file.entityChanges.first { $0.new?.name == "edited" }?.new?.range)
        XCTAssertEqual(report.diagnostics, [diagnostic])
        let concurrent = try await analyzer.analyzeConcurrently(mixedComparison(), maximumConcurrency: 2)
        XCTAssertEqual(concurrent, report)
    }

    func testCancellationWhileBuildingFlowStillPropagates() {
        var stages = AnalysisStages()
        stages.buildFlow = { _, _, _ in throw CancellationError() }

        XCTAssertThrowsError(try FlowDeltaAnalyzer(stages: stages).analyze(mixedComparison())) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testBodilessSignaturesGetNoSyntaxLimitWarning() throws {
        let comparison = RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(
                path: "Service.ts",
                revision: base,
                language: .typescript,
                text: "interface Service { fetch(value: string): void; }"
            ),
            new: SourceSnapshot(
                path: "Service.ts",
                revision: target,
                language: .typescript,
                text: "interface Service { fetch(value: string, retries: number): void; }"
            )
        )])
        let report = try FlowDeltaAnalyzer().analyze(comparison, limits: AnalysisLimits(maximumSyntaxNodesPerEntity: 1))
        let messages = report.files.flatMap(\.diagnostics).map(\.message)

        XCTAssertFalse(messages.contains { $0.hasPrefix("Skipped flow delta") }, messages.joined(separator: "\n"))
        XCTAssertTrue(
            messages.contains { $0.hasPrefix("No flow graph was available for Service.fetch") },
            "\(messages)"
        )
    }

    func testSourceAnalyzerSkipsFlowOverTheSyntaxNodeLimit() throws {
        let snapshot = try XCTUnwrap(mixedComparison().files.first?.new)
        let full = try SourceAnalyzer().analyze(snapshot)
        let edited = try XCTUnwrap(full.entities.first { $0.name == "edited" })
        let limit = edited.body.descendants.count - 1
        let limited = try SourceAnalyzer().analyze(snapshot, limits: AnalysisLimits(maximumSyntaxNodesPerEntity: limit))
        let oversized = full.entities.filter { full.graphs[$0.id] != nil && $0.body.descendants.count > limit }

        XCTAssertTrue(oversized.contains(edited))
        XCTAssertEqual(Set(limited.graphs.keys), Set(full.graphs.keys).subtracting(oversized.map(\.id)))
        XCTAssertEqual(Set(limited.dataGraphs.keys), Set(full.dataGraphs.keys).subtracting(oversized.map(\.id)))
        XCTAssertEqual(limited.diagnostics, oversized.map { entity in
            AnalysisDiagnostic(
                severity: .warning,
                code: .resourceLimit,
                message: "Skipped flow graph for \(entity.qualifiedName): \(entity.body.descendants.count) body "
                    + "syntax nodes exceed the limit of \(limit).",
                path: entity.path,
                range: entity.range
            )
        })
    }

    func testRepeatedFileComparisonIsAnalyzedOnce() throws {
        let file = try XCTUnwrap(mixedComparison().files.first)
        let single = try XCTUnwrap(FlowDeltaAnalyzer().analyze(mixedComparison()).files.first)
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [file, file, file]
        ))

        XCTAssertEqual(report.files.count, 1)
        let delta = try XCTUnwrap(report.files.first)
        XCTAssertEqual(delta.entityChanges, single.entityChanges)
        XCTAssertEqual(delta.functionDeltas, single.functionDeltas)
        XCTAssertEqual(delta.diagnostics, [AnalysisDiagnostic(
            severity: .warning,
            code: .unsupportedConstruct,
            message: "Ignored 2 repeated comparisons of Mixed.swift; each pair of paths is analyzed once.",
            path: "Mixed.swift"
        )])
        XCTAssertTrue(report.diagnostics.isEmpty)
    }
}
