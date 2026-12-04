@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import XCTest

/// Input nested deeper than `AnalysisLimits.maximumSyntaxDepth` fails its file's analysis with an error instead of
/// overflowing a stack, and input at the limit analyzes normally, even on the small stacks of Swift concurrency's and
/// Dispatch's threads.
final class DeepNestingTests: XCTestCase {
    private static let limit = AnalysisLimits.maximumSyntaxDepth
    private static let tooDeep = 5000

    func testDeeplyNestedFilesFailWithAnErrorWhileTheOtherFilesAnalyze() async throws {
        for language in NestedCallSource.languages {
            let path = NestedCallSource.path(language)
            let report = try await FlowDeltaAnalyzer().analyzeConcurrently(
                NestedCallSource.comparison(language, nesting: Self.tooDeep)
            )

            let error = AnalysisDiagnostic(
                severity: .error,
                code: .resourceLimit,
                message: "Could not analyze \(path): nestingLimitExceeded(limit: \(Self.limit)).",
                path: path
            )
            let nested = try XCTUnwrap(report.files.first { $0.comparison.path == path }, "\(language)")
            XCTAssertEqual(nested.diagnostics, [error], "\(language)")
            XCTAssertEqual(report.diagnostics, [error], "\(language)")
            let other = try XCTUnwrap(report.files.first { $0.comparison.path == "Other.swift" }, "\(language)")
            XCTAssertEqual(other.entityChanges.map(\.kind), [.modified], "\(language)")
            XCTAssertEqual(other.functionDeltas.count, 1, "\(language)")
            XCTAssertTrue(other.diagnostics.isEmpty, "\(language)")
        }
    }

    func testParsingDeeplyNestedInputFailsFastOnASmallStack() throws {
        for language in NestedCallSource.languages {
            let snapshot = NestedCallSource.snapshot(language, nesting: Self.tooDeep)
            let expected = SourceSyntaxParserError.nestingLimitExceeded(limit: Self.limit)
            let parseError = try DeepNesting.onSmallStack { () -> SourceSyntaxParserError? in
                do {
                    _ = try SourceSyntaxParser().parse(snapshot)
                    return nil
                } catch {
                    return error as? SourceSyntaxParserError
                }
            }
            XCTAssertEqual(parseError, expected, "\(language)")
            let analysisError = try DeepNesting.onSmallStack { () -> SourceSyntaxParserError? in
                do {
                    _ = try SourceAnalyzer().parse(snapshot, limits: .default)
                    return nil
                } catch {
                    return error as? SourceSyntaxParserError
                }
            }
            XCTAssertEqual(analysisError, expected, "\(language)")
        }
    }

    func testTheLimitCountsTheRootAsDepthOne() throws {
        // Each further term of a Python sum nests the sum one level deeper.
        let shallow = try SourceSyntaxParser().parse(Self.sum(2)).root.height
        let terms = Self.limit - shallow + 2

        let atLimit = try DeepNesting.onSmallStack {
            try SourceSyntaxParser().parse(Self.sum(terms)).root.height
        }
        XCTAssertEqual(atLimit, Self.limit)
        let tooDeep = Self.sum(terms + 1)
        XCTAssertThrowsError(try DeepNesting.onSmallStack { try SourceSyntaxParser().parse(tooDeep) }) { error in
            XCTAssertEqual(error as? SourceSyntaxParserError, .nestingLimitExceeded(limit: Self.limit))
        }
    }

    func testInputJustWithinTheLimitAnalyzesNormally() async throws {
        for language in NestedCallSource.languages {
            let nesting = try NestedCallSource.deepestNesting(language)
            let snapshot = NestedCallSource.snapshot(language, nesting: nesting)
            let entities = try DeepNesting.onSmallStack {
                try SourceAnalyzer().parse(snapshot, limits: .default).entities
            }
            XCTAssertEqual(entities.map(\.name), ["f", "g"], "\(language)")

            let report = try await FlowDeltaAnalyzer().analyzeConcurrently(
                NestedCallSource.comparison(language, nesting: nesting)
            )

            XCTAssertTrue(report.diagnostics.isEmpty, "\(language): \(report.diagnostics)")
            let nested = try XCTUnwrap(report.files.first { $0.comparison.path == snapshot.path }, "\(language)")
            XCTAssertTrue(nested.diagnostics.isEmpty, "\(language): \(nested.diagnostics)")
            XCTAssertEqual(nested.functionDeltas.map(\.entityChange.new?.name), ["g"], "\(language)")
            XCTAssertNotNil(report.callGraph, "\(language)")
        }
    }

    func testAFileThatFailsOnEitherSideListsNoChangesOnTheOther() async throws {
        let shallow = "func f(_ x: Int) -> Int { x }\nfunc g() -> Int { return 1 }\nfunc h() -> Int { 2 }\n"
        let nested = String(repeating: "f(", count: 70) + "1" + String(repeating: ")", count: 70)
        let deep = shallow.replacingOccurrences(of: "return 1", with: "return \(nested)")
        let otherOnly = try await FlowDeltaAnalyzer().analyzeConcurrently(Self.comparison(nested: nil))

        for (old, new) in [(shallow, deep), (deep, shallow)] {
            let report = try await FlowDeltaAnalyzer().analyzeConcurrently(Self.comparison(nested: (old, new)))

            let file = try XCTUnwrap(report.files.first { $0.comparison.path == "Nested.swift" })
            XCTAssertEqual(file.diagnostics.map(\.code), [.resourceLimit])
            XCTAssertEqual(report.diagnostics, file.diagnostics)
            XCTAssertTrue(file.entityChanges.isEmpty, "\(file.entityChanges.map(\.kind))")
            XCTAssertTrue(file.functionDeltas.isEmpty)
            XCTAssertEqual(report.entityChanges, otherOnly.entityChanges)
            XCTAssertEqual(report.functionDeltas, otherOnly.functionDeltas)
            XCTAssertEqual(report.concerns, otherOnly.concerns)
            XCTAssertEqual(report.callGraph, otherOnly.callGraph)
        }
    }

    /// A comparison that changes `other` in `Other.swift` and, given `nested`, changes `Nested.swift` from its old
    /// text to its new one.
    private static func comparison(nested: (old: String, new: String)?) -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let other = FileComparison(
            old: SourceSnapshot(
                path: "Other.swift",
                revision: base,
                language: .swift,
                text: "func other() -> Int { 1 }"
            ),
            new: SourceSnapshot(
                path: "Other.swift",
                revision: target,
                language: .swift,
                text: "func other() -> Int { 2 }"
            )
        )
        guard let nested else {
            return RevisionComparison(base: base, target: target, files: [other])
        }
        return RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: "Nested.swift", revision: base, language: .swift, text: nested.old),
                new: SourceSnapshot(path: "Nested.swift", revision: target, language: .swift, text: nested.new)
            ),
            other
        ])
    }

    func testInterdiffOfIterationsAtTheLimitCompares() async throws {
        for language in NestedCallSource.languages {
            let nesting = try NestedCallSource.deepestNesting(language)
            let previous = try await FlowDeltaAnalyzer().analyzeConcurrently(
                NestedCallSource.comparison(language, nesting: nesting)
            )
            let current = try await FlowDeltaAnalyzer().analyzeConcurrently(
                NestedCallSource.comparison(language, nesting: nesting - 1)
            )

            let interdiff = try await FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

            XCTAssertEqual(interdiff.rows.map(\.qualifiedName), ["g()"], "\(language)")
            XCTAssertTrue(interdiff.diagnostics.isEmpty, "\(language): \(interdiff.diagnostics)")
        }
    }

    /// A Python function returning the sum of `terms` ones.
    private static func sum(_ terms: Int) -> SourceSnapshot {
        let value = Array(repeating: "1", count: terms).joined(separator: " + ")
        return SourceSnapshot(
            path: "sum.py",
            revision: RevisionIdentity("target"),
            language: .python,
            text: "def g():\n    return \(value)\n"
        )
    }
}
