import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// A review of `checkout`, whose loop is unchanged while the call after it changed, for region-collapse tests.
@MainActor
enum RegionCollapseReview {
    static let summaryPrefix = "flow-collapse-summary:"

    /// The review, showing `checkout`. Graph transitions are drawn without animation unless a test turns them on, so
    /// the tests do not depend on the machine's Reduce Motion setting.
    static func makeView() throws -> FlowDeltaReviewView {
        let old = """
        func checkout(_ items: [Item]) -> Int {
            var total = 0
            for item in items {
                if item.isTaxable {
                    total += item.price + item.tax
                } else {
                    total += item.price
                }
            }
            log(total)
            return total
        }

        func refund(_ amount: Int) -> Int { amount - 1 }
        """
        let new = old
            .replacingOccurrences(of: "log(total)", with: "audit(total)")
            .replacingOccurrences(of: "amount - 1", with: "amount - 2")
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [FileComparison(
                old: SourceSnapshot(path: "Checkout.swift", revision: base, language: .swift, text: old),
                new: SourceSnapshot(path: "Checkout.swift", revision: target, language: .swift, text: new)
            )]
        ))
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        view.display(report)
        if !view.displayedFunctionName.hasPrefix("checkout") {
            let row = try XCTUnwrap(view.triageRowsWithFunctions.first { row in
                view.selectTriageRow(row)
                return view.displayedFunctionName.hasPrefix("checkout")
            })
            view.selectTriageRow(row)
        }
        return view
    }

    /// The summaries drawn.
    static func summaryIDs(in view: FlowDeltaReviewView) -> [String] {
        view.currentGraphNodeStableIDs.filter { $0.hasPrefix(summaryPrefix) }
    }

    /// The one summary drawn.
    static func summaryID(in view: FlowDeltaReviewView) throws -> String {
        let summaries = summaryIDs(in: view)
        XCTAssertEqual(summaries.count, 1, "\(view.currentGraphNodeStableIDs)")
        return try XCTUnwrap(summaries.first)
    }

    /// The region of a kind, from the analyzer's recorded regions.
    static func region(_ kind: FlowRegionKind, in view: FlowDeltaReviewView) throws -> FlowRegion {
        let function = try XCTUnwrap(view.currentFunction)
        return try XCTUnwrap(FlowGraphCollapse.regions(of: function).first { $0.kind == kind })
    }

    /// The loop's delta nodes.
    static func loopMemberIDs(in view: FlowDeltaReviewView) throws -> [String] {
        try region(.loop, in: view).nodeIDs.map(\.rawValue)
    }

    static func loopHeaderID(in view: FlowDeltaReviewView) throws -> String {
        try region(.loop, in: view).entryID.rawValue
    }

    /// The delta node whose label holds `text`.
    static func nodeID(labeled text: String, in view: FlowDeltaReviewView) throws -> StableID {
        let function = try XCTUnwrap(view.currentFunction)
        return try XCTUnwrap(function.nodes.first { ($0.new ?? $0.old)?.label.contains(text) == true }?.id)
    }
}

extension FlowDeltaReviewView {
    /// The triage rows that show a function.
    var triageRowsWithFunctions: [Int] {
        rows.indices.filter { rows[$0].entity?.function != nil }
    }
}
