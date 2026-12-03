import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The source pane shows the side a function lives on: the base for a removed function, scrolled to and selecting
/// the function, and the target otherwise, in Delta and Before / After alike. Neither graph draws an error exit that
/// no edge reaches.
@MainActor
final class ReviewFunctionSourceTests: XCTestCase {
    func testARemovedFunctionShowsTheBaseSourceSelectingTheFunction() throws {
        for presentation in [FlowReviewPresentation.delta, .beforeAfter] {
            let view = try makeReview(presentation)
            try view.selectTriageRow(row(named: "legacyDiscount", in: view))

            let function = try XCTUnwrap(view.currentFunction)
            let entity = try XCTUnwrap(function.entityChange.old)
            XCTAssertNil(function.entityChange.new)
            XCTAssertEqual(view.sourceView.displayedTitle, "Base source", "\(presentation)")
            XCTAssertEqual(view.sourceView.displayedMarks?.side, .base, "\(presentation)")
            let selection = view.sourceView.textView.selectedRange()
            XCTAssertEqual(selection.location, entity.range.start.utf16Offset, "\(presentation)")
            XCTAssertEqual(NSMaxRange(selection), entity.range.end.utf16Offset, "\(presentation)")
            let text = view.sourceView.textView.string as NSString
            XCTAssertTrue(text.substring(with: selection).hasPrefix("func legacyDiscount"), "\(presentation)")
        }
    }

    func testARemovedFunctionKeepsTheBaseSourceAcrossPresentations() throws {
        let view = try makeReview(.delta)
        try view.selectTriageRow(row(named: "legacyDiscount", in: view))
        view.setPresentation(.beforeAfter)
        XCTAssertEqual(view.sourceView.displayedTitle, "Base source")
        view.setPresentation(.delta)
        XCTAssertEqual(view.sourceView.displayedTitle, "Base source")
    }

    func testAnAddedOrModifiedFunctionShowsTheTargetSource() throws {
        for presentation in [FlowReviewPresentation.delta, .beforeAfter] {
            let view = try makeReview(presentation)
            XCTAssertEqual(view.sourceView.displayedTitle, "Target source", "\(presentation): shippingTotal")
            try view.selectTriageRow(row(named: "auditOrder", in: view))
            XCTAssertEqual(view.sourceView.displayedTitle, "Target source", "\(presentation): auditOrder")
            XCTAssertEqual(view.sourceView.displayedMarks?.side, .target, "\(presentation)")
        }
    }

    func testNeitherPresentationDrawsAnErrorExitNoEdgeReaches() throws {
        for presentation in [FlowReviewPresentation.delta, .beforeAfter] {
            let view = try makeReview(presentation)
            for name in ["shippingTotal", "legacyDiscount", "auditOrder"] {
                try view.selectTriageRow(row(named: name, in: view))
                let graphs: [FlowGraphView] = presentation == .beforeAfter
                    ? [view.graphView, view.comparisonGraphView]
                    : [view.graphView]
                for graph in graphs {
                    let drawn = try XCTUnwrap(graph.currentGraph)
                    let context = "\(presentation) \(name)"
                    let function = try XCTUnwrap(view.currentFunction)
                    let side = graph === view.comparisonGraphView ? function.newGraph : function.oldGraph
                    guard presentation == .delta || side != nil else { continue }
                    XCTAssertTrue(drawn.nodes.contains { $0.kind == .exit }, "\(context): the exit stays")
                    for node in drawn.nodes where node.kind == .errorExit {
                        XCTAssertTrue(
                            drawn.edges.contains { $0.source == node.id || $0.target == node.id },
                            "\(context): an error exit no edge reaches is drawn"
                        )
                    }
                    let reached = presentation == .delta
                        ? [function.oldGraph, function.newGraph].contains { $0.map(reachesErrorExit) == true }
                        : side.map(reachesErrorExit) == true
                    XCTAssertEqual(drawn.nodes.filter { $0.kind == .errorExit }.count, reached ? 1 : 0, context)
                }
            }
        }
    }

    func testAnErrorExitAnEdgeReachesStaysDrawn() throws {
        let old = """
        func load(_ path: String) -> Data? {
            return nil
        }
        """
        let new = """
        func load(_ path: String) throws -> Data? {
            try check(path)
            return nil
        }
        """
        let report = try makeReport(old: old, new: new)
        for presentation in [FlowReviewPresentation.delta, .beforeAfter] {
            let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
            view.reducesMotionOverride = true
            view.setPresentation(presentation)
            view.display(report)
            let target = presentation == .delta ? view.graphView : view.comparisonGraphView
            let drawn = try XCTUnwrap(target.currentGraph)
            let errorExit = try XCTUnwrap(drawn.nodes.first { $0.kind == .errorExit }, "\(presentation)")
            XCTAssertTrue(drawn.edges.contains { $0.target == errorExit.id }, "\(presentation)")
            if presentation == .beforeAfter {
                let base = try XCTUnwrap(view.graphView.currentGraph)
                XCTAssertFalse(base.nodes.contains { $0.kind == .errorExit }, "Nothing throws in the base")
            }
        }
    }

    // MARK: Helpers

    private func makeReview(_ presentation: FlowReviewPresentation) throws -> FlowDeltaReviewView {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        view.setPresentation(presentation)
        try view.display(makeShippingReport())
        return view
    }

    private func makeReport(old: String, new: String) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: "Sources/Load.swift", revision: base, language: .swift, text: old),
            new: SourceSnapshot(path: "Sources/Load.swift", revision: target, language: .swift, text: new)
        )]))
    }

    private func row(named name: String, in view: FlowDeltaReviewView) throws -> Int {
        try XCTUnwrap((0 ..< view.triageRowCount).first { row in
            view.rows[row].entity?.function?.displayName.hasPrefix(name) == true
        })
    }

    /// Whether an edge reaches the graph's error exit.
    private func reachesErrorExit(_ graph: ControlFlowGraph) -> Bool {
        graph.edges.contains { $0.source == graph.errorExitID || $0.target == graph.errorExitID }
    }
}
