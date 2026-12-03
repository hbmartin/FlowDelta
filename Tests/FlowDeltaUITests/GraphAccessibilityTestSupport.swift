import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaLayout
@testable import FlowDeltaUI
import XCTest

/// Reviews and readers for the graph's accessibility tests.
@MainActor
enum GraphAccessibilityReview {
    /// The shipping review, showing `shippingTotal`, drawn without animation.
    static func shipping(in test: XCTestCase) throws -> FlowDeltaReviewView {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        try view.display(test.makeShippingReport())
        XCTAssertTrue(view.displayedFunctionName.hasPrefix("shippingTotal"), view.displayedFunctionName)
        return view
    }

    /// A review of `checkout`, whose changed `if audit` holds an unchanged loop, so Collapse Unchanged folds the loop
    /// inside a region that stays drawn.
    static func nestedLoop() throws -> FlowDeltaReviewView {
        let old = """
        func checkout(_ items: [Item], audit: Bool) -> Int {
            var total = 0
            if audit {
                log("start")
                for item in items {
                    if item.isTaxable {
                        total += item.price + item.tax
                    } else {
                        total += item.price
                    }
                }
            }
            return total
        }
        """
        let new = old.replacingOccurrences(of: "log(\"start\")", with: "record(\"start\")")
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
        XCTAssertTrue(view.displayedFunctionName.hasPrefix("checkout"), view.displayedFunctionName)
        return view
    }

    /// The graph's accessibility children: node views and region groups.
    static func children(of graph: FlowGraphView) -> [NSObject] {
        (graph.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
    }

    /// The node IDs in the order assistive apps read them, each group's nodes in place of the group.
    static func readNodeIDs(of graph: FlowGraphView) -> [String] {
        children(of: graph).flatMap { child -> [String] in
            if let node = child as? FlowNodeView {
                return [node.stableID.rawValue]
            }
            return ((child as? NSAccessibilityElement)?.accessibilityChildren() ?? []).compactMap {
                ($0 as? FlowNodeView)?.stableID.rawValue
            }
        }
    }

    /// The region groups among the graph's children.
    static func groups(of graph: FlowGraphView) -> [NSAccessibilityElement] {
        children(of: graph).compactMap { $0 as? NSAccessibilityElement }
    }

    /// The node IDs a layout and graph put in reading order: rank, then x, then source order, then ID.
    static func expectedReadingOrder(layout: GraphLayoutResult, graph: ControlFlowGraph) -> [String] {
        graph.nodes.sorted { lhs, rhs in
            let left = (layout.ranks[lhs.id] ?? 0, layout.nodeFrames[lhs.id]?.midX ?? 0, lhs.sourceOrder)
            let right = (layout.ranks[rhs.id] ?? 0, layout.nodeFrames[rhs.id]?.midX ?? 0, rhs.sourceOrder)
            return left == right ? lhs.id < rhs.id : left < right
        }.map(\.id.rawValue)
    }

    static func identifier(ofRegion id: StableID) -> String {
        "FlowDelta.Review.GraphRegion.\(id.rawValue)"
    }
}
