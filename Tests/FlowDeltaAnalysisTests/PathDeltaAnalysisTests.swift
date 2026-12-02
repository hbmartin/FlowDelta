import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Path deltas of reports `FlowDeltaAnalyzer` makes from source.
final class PathDeltaAnalysisTests: XCTestCase {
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

    private func analyze(
        _ old: String,
        _ new: String,
        path: String = "Sources/Checkout/Shipping.swift",
        language: SourceLanguage = .swift
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: language, text: old),
                new: SourceSnapshot(path: path, revision: target, language: language, text: new)
            )
        ]))
    }

    func testShippingFixturePathKinds() throws {
        let report = try analyze(shippingOld, shippingNew)
        let paths = FlowPathDeltaReport(report: report)

        XCTAssertEqual(paths.functions.map(\.id), report.functionDeltas.map(\.id).sorted())
        let shipping = try XCTUnwrap(paths.functions.first { $0.displayName.hasPrefix("shippingTotal") })
        XCTAssertEqual(shipping.count(of: .added), 1, "The guard's else branch is a new path")
        XCTAssertEqual(shipping.count(of: .removed), 0)
        XCTAssertGreaterThan(shipping.count(of: .modified), 0, "Paths through the guard and changed condition")
        XCTAssertEqual(shipping.paths.first?.kind, .added)
        XCTAssertFalse(shipping.truncated)
        XCTAssertGreaterThan(shipping.pathCounts.new ?? 0, shipping.pathCounts.old ?? 0)

        let audit = try XCTUnwrap(paths.functions.first { $0.displayName.hasPrefix("auditOrder") })
        XCTAssertFalse(audit.paths.isEmpty)
        XCTAssertEqual(Set(audit.paths.map(\.kind)), [.added], "Every path of a new function is added")
        XCTAssertNil(audit.pathCounts.old)

        let discount = try XCTUnwrap(paths.functions.first { $0.displayName.hasPrefix("legacyDiscount") })
        XCTAssertEqual(Set(discount.paths.map(\.kind)), [.removed])
    }

    func testFormattingOnlyChangeHasNoPathChangesAfterNoiseFiltering() throws {
        // gofmt spacing and a comment inside an expression change no token.
        let old = "package clamp\n\nfunc Clamp(x int) int {\n\tif x>100 {\n\t\treturn 100\n\t}\n\treturn x\n}\n"
        let new = "package clamp\n\nfunc Clamp(x int) int {\n\tif x > 100 {\n\t\treturn /* cap */ 100\n\t}\n"
            + "\treturn x\n}\n"
        let report = try analyze(old, new, path: "clamp/clamp.go", language: .go)
        let function = try XCTUnwrap(report.functionDeltas.first)
        XCTAssertGreaterThan(function.count(of: .modified), 0, "The analyzer sees the reformatted statements")
        XCTAssertTrue(function.nodes.filter { $0.state == .modified }.allSatisfy { $0.noise == .formatting })
        XCTAssertFalse(FlowPathDeltaReport(report: report).functions.flatMap(\.paths).isEmpty)

        let paths = FlowPathDeltaReport(report: FlowNoiseFilter.apply(.hideFormatting, to: report))

        XCTAssertEqual(paths.functions.count, 1)
        XCTAssertEqual(paths.functions.first?.paths, [])
        XCTAssertEqual(paths.functions.first?.truncated, false)
    }
}
