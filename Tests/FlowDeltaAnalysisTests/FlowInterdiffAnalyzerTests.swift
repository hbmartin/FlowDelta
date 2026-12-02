import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

final class FlowInterdiffAnalyzerTests: XCTestCase {
    private typealias Sources = InterdiffSources
    private let path = InterdiffSources.path

    private var base1: String {
        Sources.file(Sources.shippingTotal, Sources.auditOrder(), Sources.legacyCheck, Sources.discount())
    }

    /// The first iteration guards `shippingTotal`, logs in `auditOrder`, removes `legacyCheck` and changes
    /// `discount`.
    private var head1: String {
        Sources.file(Sources.guardedShippingTotal, Sources.auditOrder(print: "id"), Sources.discount(rate: "5"))
    }

    /// The second iteration keeps the guard and the removal, logs differently, drops the `discount` change and adds
    /// `roundedTotal`.
    private var head2: String {
        Sources.file(
            Sources.guardedShippingTotal,
            Sources.auditOrder(print: "\"audit\", id"),
            Sources.discount(),
            Sources.newHelper
        )
    }

    private func iteration(
        base: String,
        target: String,
        revisions: (String, String),
        limits: AnalysisLimits = .default
    ) throws -> RevisionFlowDeltaReport {
        try Sources.report(base: [path: base], target: [path: target], revisions: revisions, limits: limits)
    }

    private func row(_ name: String, in interdiff: FlowInterdiff) throws -> FlowInterdiffRow {
        try XCTUnwrap(interdiff.rows.first { $0.qualifiedName.hasPrefix(name + "(") }, "No row for \(name)")
    }

    func testRowsMarkSameDifferingDroppedAndIntroducedChanges() throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"))

        let interdiff = try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

        XCTAssertEqual(interdiff.previous, FlowInterdiffRange(base: RevisionIdentity("base1"), target: .init("head1")))
        XCTAssertEqual(interdiff.current.target, RevisionIdentity("head2"))
        XCTAssertFalse(interdiff.isRebased)
        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs, .dropped, .introduced])
        XCTAssertEqual(interdiff.unchangedCount, 2)
        XCTAssertEqual(interdiff.omittedUnchangedCount, 2)
        let audit = try row("auditOrder", in: interdiff)
        XCTAssertEqual(audit.reasons, [.statements])
        XCTAssertEqual(audit.comparison, .flow)
        XCTAssertEqual(audit.nodes.map(\.change), [.modified])
        XCTAssertEqual(audit.nodes.first?.previousLabel, "print(id)")
        XCTAssertEqual(audit.nodes.first?.currentLabel, "print(\"audit\", id)")
        XCTAssertEqual(audit.nodes.first?.rebased, false)
        XCTAssertEqual(try row("discount", in: interdiff).previous?.kind, .modified)
        XCTAssertEqual(try row("roundedTotal", in: interdiff).current?.kind, .added)
        XCTAssertEqual(interdiff.diagnostics, [])
    }

    func testIncludeUnchangedListsSameChangesAndPairsRemovalsByTheirBase() throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"))

        let interdiff = try FlowInterdiffAnalyzer().interdiff(
            previous: previous,
            current: current,
            options: FlowInterdiffOptions(includeUnchanged: true)
        )

        XCTAssertEqual(interdiff.rows.count, 5)
        XCTAssertEqual(interdiff.omittedUnchangedCount, 0)
        XCTAssertEqual(try row("shippingTotal", in: interdiff).marker, .same)
        let legacy = try row("legacyCheck", in: interdiff)
        XCTAssertEqual(legacy.marker, .same)
        XCTAssertEqual(legacy.previous?.kind, .removed)
        XCTAssertEqual(legacy.current?.kind, .removed)
    }

    func testStatementsOnlyTheNewBaseChangedAreRebased() throws {
        let base2 = Sources.file(
            Sources.shippingTotal,
            Sources.auditOrder(valid: "id >= 0"),
            Sources.legacyCheck,
            Sources.discount()
        )
        let rebasedHead = Sources.file(
            Sources.guardedShippingTotal,
            Sources.auditOrder(valid: "id >= 0", print: "id"),
            Sources.discount(rate: "5")
        )
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base2, target: rebasedHead, revisions: ("base2", "head2"))

        let interdiff = try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

        XCTAssertTrue(interdiff.isRebased)
        XCTAssertEqual(interdiff.rows.map(\.qualifiedName), ["auditOrder(id: Int)"])
        let audit = try row("auditOrder", in: interdiff)
        XCTAssertEqual(audit.marker, .differs)
        XCTAssertEqual(audit.reasons, [.statements, .baseMoved])
        XCTAssertEqual(audit.nodes.map(\.currentLabel), ["let valid = id >= 0"])
        XCTAssertEqual(audit.nodes.map(\.rebased), [true])
        XCTAssertEqual(interdiff.unchangedCount, 3)
    }

    func testAChangeThatBecameARemovalDiffersByEveryStatement() throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(
            base: base1,
            target: Sources.file(Sources.guardedShippingTotal, Sources.auditOrder(print: "id")),
            revisions: ("base1", "head2")
        )

        let interdiff = try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

        let discount = try row("discount", in: interdiff)
        XCTAssertEqual(discount.marker, .differs)
        XCTAssertEqual(discount.current?.kind, .removed)
        XCTAssertEqual(discount.reasons, [.statements])
        XCTAssertEqual(discount.nodes.map(\.change), [.removed])
        XCTAssertEqual(discount.nodes.map(\.previousLabel), ["return price - price / 5"])
    }

    func testARenameBetweenIterationsDiffersInItsDeclaration() throws {
        let renamed = Sources.auditOrder(print: "id").replacingOccurrences(of: "auditOrder", with: "auditRecord")
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(
            base: base1,
            target: Sources.file(Sources.guardedShippingTotal, renamed, Sources.discount(rate: "5")),
            revisions: ("base1", "head2")
        )

        let interdiff = try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

        XCTAssertEqual(interdiff.rows.map(\.qualifiedName), ["auditRecord(id: Int)"])
        let audit = try row("auditRecord", in: interdiff)
        XCTAssertEqual(audit.reasons, [.declaration])
        XCTAssertEqual(audit.previous?.qualifiedName, "auditOrder(id: Int)")
    }

    func testFunctionsOverTheSyntaxLimitAreComparedAsWholeBodies() throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"))

        let interdiff = try FlowInterdiffAnalyzer().interdiff(
            previous: previous,
            current: current,
            options: FlowInterdiffOptions(includeUnchanged: true, maximumSyntaxNodesPerEntity: 3)
        )

        let audit = try row("auditOrder", in: interdiff)
        XCTAssertEqual(audit.marker, .differs)
        XCTAssertEqual(audit.comparison, .body)
        XCTAssertEqual(audit.reasons, [.body])
        XCTAssertEqual(audit.nodes, [])
        XCTAssertEqual(try row("shippingTotal", in: interdiff).marker, .same)
        XCTAssertEqual(interdiff.diagnostics.map(\.code), [.resourceLimit])
        XCTAssertEqual(interdiff.diagnostics.first?.path, path)
        XCTAssertTrue(interdiff.diagnostics.first?.message.contains("auditOrder(id: Int)") == true)
    }

    func testFunctionsWithoutFlowGraphsAreComparedAsWholeBodies() throws {
        let limits = AnalysisLimits(maximumFlowNodesPerFunction: 3)
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"), limits: limits)
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"), limits: limits)

        let interdiff = try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

        let audit = try row("auditOrder", in: interdiff)
        XCTAssertEqual(audit.comparison, .body)
        XCTAssertEqual(audit.reasons, [.body])
        XCTAssertNil(audit.current?.functionID)
        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs, .dropped, .introduced])
        XCTAssertTrue(interdiff.diagnostics.contains { $0.message.contains("auditOrder(id: Int)") })
    }

    func testSavedJSONReportsGiveTheSameInterdiff() throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaInterdiffJSON-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Save each report in the bare shape `--emit json` writes: the report's keys plus `schemaVersion`.
        let saved = try [previous, current].enumerated().map { index, report in
            var object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any]
            )
            object["schemaVersion"] = 1
            let file = directory.appendingPathComponent("iteration-\(index).json")
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            return try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: Data(contentsOf: file))
        }
        let fromJSON = try FlowInterdiffAnalyzer().interdiff(previous: saved[0], current: saved[1])
        let fromAnalysis = try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)

        XCTAssertEqual(fromJSON, fromAnalysis)
        XCTAssertEqual(fromJSON.rows.count, 3)
    }

    func testACancelledTaskStopsComparingPairs() async throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"))

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try FlowInterdiffAnalyzer().interdiff(previous: previous, current: current)
        }

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testInterdiffIsDeterministicUnderShuffledReportContents() throws {
        let previous = try iteration(base: base1, target: head1, revisions: ("base1", "head1"))
        let current = try iteration(base: base1, target: head2, revisions: ("base1", "head2"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let options = FlowInterdiffOptions(includeUnchanged: true)

        let expected = try encoder.encode(
            FlowInterdiffAnalyzer().interdiff(previous: previous, current: current, options: options)
        )
        for rotation in 1 ... 3 {
            let shuffled = try FlowInterdiffAnalyzer().interdiff(
                previous: Self.shuffling(previous, rotation: rotation),
                current: Self.shuffling(current, rotation: rotation + 1),
                options: options
            )
            XCTAssertEqual(try encoder.encode(shuffled), expected)
        }
    }

    func testTwoIterationsOfABranchInARepositoryOneOfThemRebased() async throws {
        let repository = try InterdiffGitRepository()
        try repository.write(base1, to: path)
        let firstBase = try repository.commit("Base")
        try repository.git("checkout", "-q", "-b", "topic")
        try repository.write(head1, to: path)
        let firstHead = try repository.commit("Iteration 1")
        try repository.git("checkout", "-q", "main")
        try repository.write(
            Sources.file(
                Sources.shippingTotal,
                Sources.auditOrder(valid: "id >= 0"),
                Sources.legacyCheck,
                Sources.discount()
            ),
            to: path
        )
        let secondBase = try repository.commit("Upstream")
        try repository.git("checkout", "-q", "-b", "topic-v2")
        try repository.write(
            Sources.file(
                Sources.guardedShippingTotal,
                Sources.auditOrder(valid: "id >= 0", print: "id"),
                Sources.discount(),
                Sources.newHelper
            ),
            to: path
        )
        let secondHead = try repository.commit("Iteration 2")

        let interdiff = try await FlowInterdiffAnalyzer().interdiff(
            previous: .commits(firstBase, firstHead),
            current: .commits(secondBase, secondHead),
            maximumConcurrency: 2
        ) { spec in
            try repository.comparison(spec)
        }

        XCTAssertEqual(interdiff.previous, FlowInterdiffRange(base: .init(firstBase), target: .init(firstHead)))
        XCTAssertEqual(interdiff.current, FlowInterdiffRange(base: .init(secondBase), target: .init(secondHead)))
        XCTAssertTrue(interdiff.isRebased)
        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs, .dropped, .introduced])
        let audit = try row("auditOrder", in: interdiff)
        XCTAssertEqual(audit.reasons, [.statements, .baseMoved])
        XCTAssertEqual(audit.nodes.map(\.rebased), [true])
        XCTAssertEqual(try row("discount", in: interdiff).marker, .dropped)
        XCTAssertEqual(try row("roundedTotal", in: interdiff).marker, .introduced)
        XCTAssertEqual(interdiff.unchangedCount, 2)
    }

    /// The same report with each file's entity changes and function deltas rotated and reversed.
    private static func shuffling(_ report: RevisionFlowDeltaReport, rotation: Int) -> RevisionFlowDeltaReport {
        func rotated<Element>(_ values: [Element]) -> [Element] {
            guard !values.isEmpty else { return values }
            let shift = rotation % values.count
            return Array((values[shift...] + values[..<shift]).reversed())
        }
        return RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files.map { file in
                FileFlowDelta(
                    comparison: file.comparison,
                    entityChanges: rotated(file.entityChanges),
                    functionDeltas: rotated(file.functionDeltas),
                    diagnostics: file.diagnostics
                )
            },
            callGraph: report.callGraph,
            diagnostics: report.diagnostics
        )
    }
}
