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
        try analyze([(path, shippingOld, shippingNew)])
    }

    /// The report of each file's base and target text.
    private func analyze(_ files: [(path: String, old: String, new: String)]) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: files.map {
            FileComparison(
                old: SourceSnapshot(path: $0.path, revision: base, language: .swift, text: $0.old),
                new: SourceSnapshot(path: $0.path, revision: target, language: .swift, text: $0.new)
            )
        }))
    }

    private func assertNotFound(
        _ query: FlowExplainQuery,
        in explainer: FlowExplainer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try explainer.explain(query), "\(query)", file: file, line: line) { error in
            XCTAssertEqual(error as? FlowExplainError, .notFound(query), file: file, line: line)
        }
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

        // Line 11 is `if priority { total += 15 }`, whose statement changed.
        let line = try explainer.explain(.location(path: path, line: 11))
        let node = try XCTUnwrap(line.node)
        XCTAssertEqual(line.function.name, "shippingTotal(_ items: [Item],priority: Bool)")
        XCTAssertEqual(line.side, .target)
        XCTAssertEqual(node.label, "total += 15")
        XCTAssertEqual(node.newLine, 10)
        XCTAssertEqual(node.state, .modified)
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

        let removed = try explainer.explain(.function(name: "legacyDiscount"))
        XCTAssertEqual(removed.function.change.kind, .removed)
        XCTAssertNil(removed.function.change.newName)

        XCTAssertThrowsError(try explainer.explain(.function(name: "ShippingPolicy"))) { error in
            XCTAssertEqual(error as? FlowExplainError, .notFound(.function(name: "ShippingPolicy")))
        }
    }

    func testALineNoTargetFunctionCoversFallsBackToTheBase() throws {
        let explainer = try FlowExplainer(report: analyze())

        // `legacyDiscount` was on base line 14, which is the blank line between two functions in the target.
        let removed = try explainer.explain(.location(path: path, line: 14))
        XCTAssertEqual(removed.function.name, "legacyDiscount(_ total: Int)")
        XCTAssertEqual(removed.side, .base)
        let node = try XCTUnwrap(removed.node)
        XCTAssertEqual(node.state, .removed)
        XCTAssertEqual(node.oldLine, 13)

        // Target line 13 is `shippingTotal`'s closing brace, which has no node.
        let brace = try explainer.explain(.location(path: path, line: 13))
        XCTAssertEqual(brace.function.name, "shippingTotal(_ items: [Item],priority: Bool)")
        XCTAssertEqual(brace.side, .target)
        XCTAssertNil(brace.node)

        // Line 19 is the type in the target and nothing in the base.
        assertNotFound(.location(path: path, line: 19), in: explainer)
        assertNotFound(.location(path: path, line: 14, side: .target), in: explainer)
    }

    func testAMethodRemovedFromAKeptTypeIsFoundOnItsBaseLines() throws {
        let old = """
        struct Cart {
            func total() -> Int {
                return 1
            }

            func legacyDiscount(_ total: Int) -> Int {
                let rate = 10
                return total > 100 ? rate : 0
            }

            let name = "cart"
        }
        """
        let new = """
        struct Cart {
            func total() -> Int {
                return 2
            }

            // Discounts are the server's job now,
            // so the cart no longer works them out.

            let name = "cart"
        }
        """
        let explainer = try FlowExplainer(report: analyze([("Sources/Cart.swift", old, new)]))

        // Target line 7 is a comment inside `Cart`, which is no callable, so the base's line 7 is read.
        let removed = try explainer.explain(.location(path: "Sources/Cart.swift", line: 7))
        XCTAssertEqual(removed.function.name, "Cart.legacyDiscount(_ total: Int)")
        XCTAssertEqual(removed.side, .base)
        XCTAssertEqual(removed.node?.label, "let rate = 10")

        let kept = try explainer.explain(.location(path: "Sources/Cart.swift", line: 3))
        XCTAssertEqual(kept.function.name, "Cart.total()")
        XCTAssertEqual(kept.node?.label, "return 2")

        // Line 5 is blank inside `Cart` on both sides.
        assertNotFound(.location(path: "Sources/Cart.swift", line: 5), in: explainer)
        assertNotFound(.location(path: "Sources/Cart.swift", line: 7, side: .target), in: explainer)
    }

    func testAMovedFunctionIsFoundOnTheBaseLinesOfItsOldFile() throws {
        let explainer = try FlowExplainer(report: analyze([
            ("Sources/Old.swift", """
            func keep() -> Int { 1 }

            func price(_ value: Int) -> Int {
                let doubled = value * 2
                return doubled + 1
            }
            """, "func keep() -> Int { 1 }"),
            ("Sources/Pricing.swift", "func other() -> Int { 2 }", """
            func other() -> Int { 2 }

            // Prices moved here from Old.swift,
            // and now triple the value.

            func price(_ value: Int) -> Int {
                let doubled = value * 3
                return doubled + 1
            }
            """)
        ]))

        let old = try explainer.explain(.location(path: "Sources/Old.swift", line: 4))
        XCTAssertEqual(old.function.name, "price(_ value: Int)")
        XCTAssertEqual(old.function.change.kind, .moved)
        XCTAssertEqual(old.side, .base)
        XCTAssertEqual(old.node?.oldLine, 3)

        let new = try explainer.explain(.location(path: "Sources/Pricing.swift", line: 7))
        XCTAssertEqual(new.node?.id, old.node?.id)
        XCTAssertEqual(new.side, .target)

        // Pricing.swift's base has nothing on line 4, whatever Old.swift had there.
        assertNotFound(.location(path: "Sources/Pricing.swift", line: 4), in: explainer)
        assertNotFound(.location(path: "Sources/Pricing.swift", line: 4, side: .base), in: explainer)
    }

    func testAChangedStatementBesideARetainedHeaderIsTheLine() throws {
        let old = """
        func fee(priority: Bool) -> Int {
            var total = 0
            if priority { total += 10 }
            return total
        }
        """
        let new = """
        func fee(priority: Bool) -> Int {
            var total = 0
            if priority { total += 15 }
            return total
        }
        """
        let explainer = try FlowExplainer(report: analyze([("Sources/Fee.swift", old, new)]))

        let line = try explainer.explain(.location(path: "Sources/Fee.swift", line: 3))
        let node = try XCTUnwrap(line.node)
        XCTAssertEqual(node.label, "total += 15")
        XCTAssertEqual(node.state, .modified)
    }

    func testALineOfANestedFunctionIsTheNestedFunctions() throws {
        let old = """
        func outer() -> Int {
            func inner() -> Int {
                return 1
            }
            return inner()
        }
        """
        let new = """
        func outer() -> Int {
            func inner() -> Int {
                return 2
            }
            return inner() + 1
        }
        """
        let explainer = try FlowExplainer(report: analyze([("Sources/Nested.swift", old, new)]))

        let expected: [(Int, String, String?)] = [
            (1, "outer()", nil), (2, "inner()", nil), (3, "inner()", "return 2"), (4, "inner()", nil),
            (5, "outer()", "return inner() + 1"), (6, "outer()", nil)
        ]
        for (line, function, label) in expected {
            let explanation = try explainer.explain(.location(path: "Sources/Nested.swift", line: line))
            XCTAssertEqual(explanation.function.name, function, "line \(line)")
            XCTAssertEqual(explanation.node?.label, label, "line \(line)")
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
