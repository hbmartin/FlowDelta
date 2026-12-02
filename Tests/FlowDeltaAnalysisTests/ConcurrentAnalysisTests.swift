@testable import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

final class ConcurrentAnalysisTests: XCTestCase {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// Cases whose delta still depends on dictionary order. Swift seeds each dictionary with its storage address, so
    /// a concurrent run, which allocates on other threads, can order them differently from a serial one.
    /// `MatchedFlowDeltaBuilder.buildDataEdgeDeltas` pairs `collectSyntax`'s data edges through
    /// `unmatchedNew.values.first`; remove this exclusion once pairing is deterministic (wave 2, A6).
    private static let dictionaryOrderedCases: Set = ["3af3d1d-collect-syntax"]

    /// Every minimality case as one revision, each under its own directory, plus a function that moves between
    /// files and a file that parses with errors, so the revision spans every language and change kind.
    private static func corpus() throws -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let cases = try MinimalityCorpus.load().filter { !dictionaryOrderedCases.contains($0.directoryName) }
        var files = cases.map { loaded in
            let path = "\(loaded.directoryName)/\(loaded.definition.path)"
            let language = loaded.definition.language
            return FileComparison(
                old: loaded.oldText.map { SourceSnapshot(path: path, revision: base, language: language, text: $0) },
                new: loaded.newText.map { SourceSnapshot(path: path, revision: target, language: language, text: $0) }
            )
        }
        let moved = "func relocated(_ values: [Int]) -> Int {\n    values.reduce(0, +)\n}\n"
        files.append(FileComparison(
            old: SourceSnapshot(path: "Legacy.swift", revision: base, language: .swift, text: moved),
            new: nil
        ))
        files.append(FileComparison(
            old: nil,
            new: SourceSnapshot(path: "Modern.swift", revision: target, language: .swift, text: moved)
        ))
        let broken = "func broken(_ value: Int) -> Int {\n    if value > 0 { return value \n    return 0\n}\n"
        files.append(FileComparison(
            old: SourceSnapshot(path: "Broken.swift", revision: base, language: .swift, text: "func broken() {}\n"),
            new: SourceSnapshot(path: "Broken.swift", revision: target, language: .swift, text: broken)
        ))
        return RevisionComparison(base: base, target: target, files: files)
    }

    private static func smallComparison() -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: "Small.swift", revision: base, language: .swift, text: "func run() { print(0) }"),
            new: SourceSnapshot(
                path: "Small.swift",
                revision: target,
                language: .swift,
                text: "func run() { print(1) }"
            )
        )])
    }

    func testConcurrentAnalysisMatchesTheSerialReportByteForByte() async throws {
        let comparison = try Self.corpus()
        let serial = try Self.encoder.encode(FlowDeltaAnalyzer().analyze(comparison))

        for width in [1, 3, 64] {
            let report = try await FlowDeltaAnalyzer().analyzeConcurrently(comparison, maximumConcurrency: width)
            XCTAssertEqual(try Self.encoder.encode(report), serial, "maximumConcurrency \(width)")
        }
    }

    func testConcurrentAnalysisMatchesTheSerialDiagnosticsUnderLimits() async throws {
        let comparison = try Self.corpus()
        let limits = AnalysisLimits(
            maximumSyntaxNodesPerFile: 6000,
            maximumSyntaxNodesPerEntity: 600,
            maximumFlowNodesPerFunction: 8
        )
        let serial = try FlowDeltaAnalyzer().analyze(comparison, limits: limits)
        let diagnostics = serial.files.flatMap(\.diagnostics)
        XCTAssertEqual(Set(diagnostics.map(\.code)), [.partialParse, .resourceLimit, .unsupportedConstruct])
        for prefix in ["Skipped flow graph", "Skipped flow delta", "No flow graph", "Could not analyze"] {
            XCTAssertTrue(diagnostics.contains { $0.message.hasPrefix(prefix) }, prefix)
        }
        XCTAssertFalse(serial.diagnostics.isEmpty, "a file over the node limit reports an error")

        let report = try await FlowDeltaAnalyzer().analyzeConcurrently(
            comparison,
            limits: limits,
            maximumConcurrency: 4
        )
        XCTAssertEqual(try Self.encoder.encode(report), try Self.encoder.encode(serial))
    }

    func testConcurrentAnalysisTreatsAWidthBelowOneAsOne() async throws {
        let comparison = Self.smallComparison()
        let report = try await FlowDeltaAnalyzer().analyzeConcurrently(comparison, maximumConcurrency: 0)

        XCTAssertEqual(
            try Self.encoder.encode(report),
            try Self.encoder.encode(FlowDeltaAnalyzer().analyze(comparison))
        )
    }

    func testCancelledConcurrentAnalysisThrowsACancellationError() async throws {
        let comparison = try Self.corpus()
        let analysis = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FlowDeltaAnalyzer().analyzeConcurrently(comparison)
        }
        do {
            _ = try await analysis.value
            XCTFail("Expected the cancelled analysis to throw")
        } catch is CancellationError {}
    }

    func testConcurrentCancellationAfterGroupingDoesNotReturnAReport() async throws {
        let analyzer = FlowDeltaAnalyzer { report in
            let concerns = try HeuristicConcernGrouper().regroupedConcerns(for: report)
            withUnsafeCurrentTask { $0?.cancel() }
            return concerns
        }
        let comparison = Self.smallComparison()
        let analysis = Task { try await analyzer.analyzeConcurrently(comparison) }
        do {
            _ = try await analysis.value
            XCTFail("Expected analysis to throw before returning the grouped report")
        } catch is CancellationError {}
    }

    func testEventsArriveInStageOrderAndFinishWithTheReport() async throws {
        let comparison = try Self.corpus()
        let serial = try FlowDeltaAnalyzer().analyze(comparison)
        var events: [FlowDeltaAnalysisEvent] = []
        for try await event in FlowDeltaAnalyzer().analysisEvents(for: comparison, maximumConcurrency: 4) {
            events.append(event)
        }

        XCTAssertEqual(events.map(Self.stage(of:)), events.map(Self.stage(of:)).sorted())
        XCTAssertEqual(events.first, .started(fileCount: comparison.files.count))
        let triaged = events.compactMap { event -> FileFlowDelta? in
            guard case let .fileTriaged(path, changes) = event else { return nil }
            return serial.files.first { $0.path == path && $0.entityChanges == changes }
        }
        XCTAssertEqual(triaged.map(\.path), serial.files.map(\.path))
        let functions = events.compactMap { event -> FunctionFlowDelta? in
            guard case let .functionDelta(function) = event else { return nil }
            return function
        }
        XCTAssertEqual(functions.map(\.id).sorted(), serial.functionDeltas.map(\.id).sorted())
        XCTAssertEqual(Set(functions), Set(serial.functionDeltas))
        XCTAssertTrue(try events.contains(.callGraph(XCTUnwrap(serial.callGraph))))
        XCTAssertTrue(events.contains(.concerns(serial.concerns ?? [])))
        guard case let .finished(report) = events.last else {
            return XCTFail("Expected the last event to carry the report")
        }
        XCTAssertEqual(try Self.encoder.encode(report), try Self.encoder.encode(serial))
    }

    func testFunctionDeltaEventsFollowTriageOrder() async throws {
        let comparison = try Self.corpus()
        var functions: [FunctionFlowDelta] = []
        for try await event in FlowDeltaAnalyzer().analysisEvents(for: comparison, maximumConcurrency: 8) {
            if case let .functionDelta(function) = event {
                functions.append(function)
            }
        }
        let serial = try FlowDeltaAnalyzer().analyze(comparison)
        let triageOrder = serial.files.flatMap { file in
            file.entityChanges.compactMap { change in file.functionDeltas.first { $0.entityChange == change }?.id }
        }

        XCTAssertEqual(functions.map(\.id), triageOrder)
    }

    func testCancellingTheConsumerCancelsTheAnalysis() async {
        let grouping = expectation(description: "grouping started")
        let observed = expectation(description: "grouping observed the cancellation")
        let analyzer = FlowDeltaAnalyzer { _ in
            grouping.fulfill()
            let deadline = Date().addingTimeInterval(60)
            while !Task.isCancelled, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            if Task.isCancelled {
                observed.fulfill()
            }
            return []
        }
        let comparison = Self.smallComparison()
        let consumer = Task {
            var events: [FlowDeltaAnalysisEvent] = []
            for try await event in analyzer.analysisEvents(for: comparison) {
                events.append(event)
            }
            return events
        }
        await fulfillment(of: [grouping], timeout: 60)
        consumer.cancel()
        await fulfillment(of: [observed], timeout: 60)

        let events = try? await consumer.value
        XCTAssertFalse(events?.contains { Self.stage(of: $0) == 5 } ?? false, "a cancelled stream reports no report")
    }

    /// The position of an event's stage in the order the stream guarantees.
    private static func stage(of event: FlowDeltaAnalysisEvent) -> Int {
        switch event {
        case .started: 0
        case .fileTriaged: 1
        case .functionDelta: 2
        case .callGraph: 3
        case .concerns: 4
        case .finished: 5
        }
    }
}
