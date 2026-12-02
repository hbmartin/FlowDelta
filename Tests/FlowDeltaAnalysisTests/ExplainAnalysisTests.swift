import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Explanations of reports `FlowDeltaAnalyzer` makes from source. Causality rules are still changing, so these tests
/// check the shape of an explanation (every chain reaches a change) rather than exact counts.
final class ExplainAnalysisTests: XCTestCase {
    private let path = "Sources/Checkout/Shipping.swift"

    /// The shipping fixture the review view tests and the reference app use.
    private let shippingOld = """
    func shippingTotal(_ items: [Item], priority: Bool) -> Int {
        var total = 0
        for item in items {
            if item.isTaxable {
                total += item.price + item.tax
            } else {
                total += item.price
            }
        }
        if priority { total += 10 }
        return total
    }

    func legacyDiscount(_ total: Int) -> Int { total > 100 ? 10 : 0 }

    struct ShippingPolicy { let surcharge = 10 }
    """

    private let shippingNew = """
    func shippingTotal(_ items: [Item], priority: Bool) -> Int {
        guard !items.isEmpty else { return 0 }
        var total = 0
        for item in items {
            if item.requiresTax {
                total += item.price + item.tax
            } else {
                total += item.price
            }
        }
        if priority { total += 15 }
        return total
    }

    func auditOrder(_ items: [Item]) {
        for item in items { audit(item) }
    }

    struct ShippingPolicy { let surcharge = 15 }
    """

    private func analyze() throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: .swift, text: shippingOld),
                new: SourceSnapshot(path: path, revision: target, language: .swift, text: shippingNew)
            )
        ]))
    }

    /// Every chain under `causes` ends at a change, or stops early for a reason it names.
    private func assertChainsEnd(_ causes: [FlowExplainCause], file: StaticString = #filePath, line: UInt = #line) {
        for cause in causes {
            XCTAssertFalse(cause.links.isEmpty, file: file, line: line)
            if cause.causes.isEmpty {
                XCTAssertNotNil(cause.end, "\(cause.label ?? "?") ends without a reason", file: file, line: line)
            } else {
                XCTAssertNil(cause.end, file: file, line: line)
                assertChainsEnd(cause.causes, file: file, line: line)
            }
        }
    }

    /// The ends of every chain under `causes`.
    private func ends(_ causes: [FlowExplainCause]) -> [FlowExplainChainEnd] {
        causes.flatMap { cause in cause.end.map { [$0] } ?? ends(cause.causes) }
    }

    func testEveryAffectedNodeTracesBackToAChange() throws {
        let report = try analyze()
        let explainer = FlowExplainer(report: report, options: FlowExplainOptions(
            paths: FlowPathDeltaReport(report: report)
        ))
        let function = try XCTUnwrap(report.functionDeltas.first { $0.displayName.hasPrefix("shippingTotal") })
        let affected = function.nodes.filter { $0.state == .affected }
        XCTAssertFalse(affected.isEmpty, "The changed guard and conditions affect later statements")

        for node in affected {
            let explanation = try explainer.explain(.node(id: node.id))
            let explained = try XCTUnwrap(explanation.node)
            XCTAssertEqual(explanation.function.id, function.id)
            XCTAssertEqual(explained.state, .affected)
            XCTAssertFalse(explained.causes.isEmpty, explained.label)
            assertChainsEnd(explained.causes)
            XCTAssertTrue(ends(explained.causes).contains(.changed), "\(explained.label) reaches a change")
            XCTAssertFalse(explained.backwardSlice.changedNodes.isEmpty, explained.label)
            XCTAssertNotNil(explained.paths)
        }
    }

    func testLocationAndFunctionQueriesFindTheChangedCode() throws {
        let report = try analyze()
        let explainer = FlowExplainer(report: report)

        // Line 11 is `if priority { total += 15 }`.
        let line = try explainer.explain(.location(path: path, line: 11))
        let node = try XCTUnwrap(line.node)
        XCTAssertEqual(line.function.name, "shippingTotal(_ items: [Item],priority: Bool)")
        XCTAssertEqual(node.newLine, 10)
        XCTAssertNotEqual(node.state, .retained)
        XCTAssertFalse(node.steps.isEmpty, "A walkthrough step covers the changed line")

        let function = try explainer.explain(.function(name: "shippingTotal")).function
        XCTAssertEqual(
            try explainer.explain(.function(name: "shippingTotal(_ items: [Item],priority: Bool)")).function,
            function
        )
        XCTAssertEqual(function.change.kind, .modified)
        XCTAssertGreaterThan(function.counts.added, 0)
        XCTAssertFalse(function.triggers.isEmpty)
        XCTAssertGreaterThanOrEqual(function.triggerCount, function.triggers.count)

        // `legacyDiscount` exists only in the base, after the target's last declaration ends.
        let removed = try explainer.explain(.function(name: "legacyDiscount"))
        XCTAssertEqual(removed.function.change.kind, .removed)
        XCTAssertNil(removed.function.change.newName)

        XCTAssertThrowsError(try explainer.explain(.function(name: "ShippingPolicy"))) { error in
            XCTAssertEqual(error as? FlowExplainError, .notFound(.function(name: "ShippingPolicy")))
        }
    }

    func testExplanationsOfAnAnalyzedReportRoundTripThroughJSON() throws {
        let report = try analyze()
        let explainer = FlowExplainer(report: report)
        let function = try XCTUnwrap(report.functionDeltas.first { $0.displayName.hasPrefix("shippingTotal") })
        for node in function.nodes {
            let explanation = try explainer.explain(.node(id: node.id))
            let data = try JSONEncoder().encode(explanation)
            XCTAssertEqual(try JSONDecoder().decode(FlowExplanation.self, from: data), explanation)
        }
    }
}
