import AppKit
import FlowDeltaCore
import FlowDeltaLayout
@testable import FlowDeltaUI
import XCTest

/// Nodes are sized to their labels within fixed bounds, and labels longer than three lines end in an ellipsis.
@MainActor
final class FlowNodeMetricsTests: XCTestCase {
    func testSizesStayWithinTheirBounds() {
        let metrics = FlowNodeMetrics()
        let labels = [
            "", "x", "Entry", "guard !items.isEmpty", "var total = 0\nvia control",
            String(repeating: "veryLongIdentifierWithoutSpaces", count: 6),
            Array(repeating: "word", count: 120).joined(separator: " "),
            "a\nb\nc\nd\ne\nf"
        ]
        for label in labels {
            let size = metrics.size(for: label)
            XCTAssertGreaterThanOrEqual(size.width, 132, label)
            XCTAssertLessThanOrEqual(size.width, 240, label)
            XCTAssertGreaterThanOrEqual(size.height, 40, label)
            XCTAssertLessThanOrEqual(size.height, 120, label)
            XCTAssertEqual(size.width, size.width.rounded(), "Sizes are whole points: \(label)")
            XCTAssertEqual(size.height, size.height.rounded(), "Sizes are whole points: \(label)")
        }
        XCTAssertEqual(metrics.size(for: "Entry"), CGSize(width: 132, height: 40), "A short label gets the minimum")
        XCTAssertEqual(metrics.size(for: Array(repeating: "word", count: 120).joined(separator: " ")).width, 240)
    }

    func testWideLabelsWidenTheirNodeUpToTheMaximum() {
        let metrics = FlowNodeMetrics()
        let short = metrics.size(for: "return total")
        let wide = metrics.size(for: "let discountedSubtotal = subtotal")

        XCTAssertEqual(short.width, 132)
        XCTAssertGreaterThan(wide.width, 132)
        XCTAssertLessThan(wide.width, 240)
        XCTAssertEqual(metrics.layout("let discountedSubtotal = subtotal", width: wide.width).lines.count, 1)
    }

    func testLongLabelsWrapToAtMostThreeLinesEndingInAnEllipsis() {
        let metrics = FlowNodeMetrics()
        let label = Array(repeating: "item.price", count: 40).joined(separator: " + ")
        let size = metrics.size(for: label)
        let layout = metrics.layout(label, width: size.width)

        XCTAssertEqual(layout.lines.count, 3)
        XCTAssertTrue(layout.lines[2].hasSuffix("\u{2026}"), layout.lines[2])
        XCTAssertFalse(layout.lines[0].hasSuffix("\u{2026}"))
        XCTAssertEqual(size.height, (3 * layout.lineHeight + 2 * FlowNodeMetrics.verticalPadding).rounded(.up))
        for line in layout.lines {
            XCTAssertLessThanOrEqual(metrics.width(of: line), size.width - 2 * FlowNodeMetrics.horizontalPadding, line)
        }

        XCTAssertEqual(
            metrics.layout("a\nb\nc\nd", width: 132).lines,
            ["a", "b", "c d"],
            "Lines past the third join the third, which ends in an ellipsis only when text is hidden"
        )
    }

    func testAShortNodeShowsOnlyTheLinesThatFit() {
        let metrics = FlowNodeMetrics()
        let label = Array(repeating: "word", count: 60).joined(separator: " ")

        XCTAssertEqual(metrics.layout(label, width: 132, height: 40).lines.count, 2)
        XCTAssertEqual(metrics.layout(label, width: 132, height: 10).lines.count, 1)
    }

    func testMeasuringIsCachedByLabelAndFont() {
        let metrics = FlowNodeMetrics()
        let graph = makeGraph(labels: ["Entry", "guard !items.isEmpty", "return 0", "return 0", "Exit"])

        let first = metrics.sizes(for: graph)
        let typeset = metrics.typesetCount
        let measured = metrics.lineMeasurementCount
        let second = metrics.sizes(for: graph)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 5)
        XCTAssertEqual(typeset, 4, "Each distinct label is typeset once")
        XCTAssertEqual(measured, 4, "Each distinct label's one line is measured once")
        XCTAssertEqual(metrics.typesetCount, typeset, "A second pass typesets nothing")
        XCTAssertEqual(metrics.lineMeasurementCount, measured, "A second pass measures nothing")

        let larger = FlowNodeMetrics(font: NSFont.systemFont(ofSize: 18, weight: .medium))
        XCTAssertGreaterThan(larger.size(for: "guard !items.isEmpty").width, first[graph.nodes[1].id]?.width ?? 0)
    }

    /// Showing new nodes typesets each label once, when it is measured for the layout; drawing the node reuses that
    /// layout, whatever the node's height allows.
    func testShowingNewNodesTypesetsEachLabelOnce() {
        let metrics = FlowNodeMetrics.shared
        let tag = UUID().uuidString.prefix(8)
        let short = [
            "Entry \(tag)", "guard !items.isEmpty \(tag)", "var total = 0\nvia control \(tag)",
            "let discountedSubtotal = subtotal * rate \(tag)", "Exit \(tag)"
        ]
        let truncating = Array(repeating: "item.price", count: 40).joined(separator: " + ") + " \(tag)"
        let lines = short.map { $0.split(separator: "\n").count }.reduce(0, +)
        let typeset = metrics.typesetCount
        let measured = metrics.lineMeasurementCount

        _ = metrics.sizes(for: makeGraph(labels: short))
        XCTAssertEqual(metrics.typesetCount - typeset, short.count, "Measuring typesets each label once")
        XCTAssertEqual(metrics.lineMeasurementCount - measured, lines, "and measures each of its lines once")

        let graph = makeGraph(labels: short + [truncating])
        let sizes = metrics.sizes(for: graph)
        let measuredTypesets = metrics.typesetCount
        let measuredLines = metrics.lineMeasurementCount
        XCTAssertEqual(measuredTypesets - typeset, short.count + 1)
        let view = FlowGraphView(frame: CGRect(x: 0, y: 0, width: 800, height: 900))
        let layout = DominatorAnchoredLayout().layout(graph: graph, nodeSizes: sizes)
        view.display(graph: graph, layout: layout)
        view.layoutSubtreeIfNeeded()
        view.display(graph: graph, layout: layout)
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(metrics.typesetCount, measuredTypesets, "Drawing reuses the measured layouts")
        XCTAssertEqual(metrics.lineMeasurementCount, measuredLines, "Drawing measures nothing, even to truncate")
        for node in graph.nodes {
            let nodeView = view.nodeView(withStableID: node.id.rawValue)
            XCTAssertEqual(
                nodeView?.labelLayer.string as? String,
                metrics.layout(node.label, width: sizes[node.id]?.width ?? 0).text
            )
        }
    }

    func testCachedMeasuringCostsFarLessThanTheLayoutItFeeds() {
        let metrics = FlowNodeMetrics()
        let graph = makeGraph(labels: (0 ..< 30).map { "let value\($0) = compute(\($0), scale: factor)" })
        let engine = DominatorAnchoredLayout()
        let clock = ContinuousClock()
        _ = metrics.sizes(for: graph)
        var measuring = Duration.zero
        var laying = Duration.zero
        for _ in 0 ..< 40 {
            let start = clock.now
            let sizes = metrics.sizes(for: graph)
            let measured = clock.now
            _ = engine.layout(graph: graph, nodeSizes: sizes)
            measuring += measured - start
            laying += clock.now - measured
        }
        XCTAssertLessThan(measuring, laying / 2, "measuring \(measuring), layout \(laying)")
    }

    func testDeltaAndBeforeAfterGraphsUseMeasuredSizes() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        let projection = try XCTUnwrap(view.currentProjection)
        let metrics = FlowNodeMetrics.shared
        for node in projection.graph.nodes {
            let frame = try XCTUnwrap(view.graphView.nodeView(withStableID: node.id.rawValue)?.frame, node.label)
            XCTAssertEqual(frame.size, metrics.size(for: node.label), node.label)
        }

        view.setPresentation(.beforeAfter)
        let function = try XCTUnwrap(view.currentFunction)
        for (graph, graphView) in [(function.oldGraph, view.graphView), (function.newGraph, view.comparisonGraphView)] {
            for node in try XCTUnwrap(graph?.withoutUnreachedErrorExit).nodes {
                let frame = try XCTUnwrap(graphView.nodeView(withStableID: node.id.rawValue)?.frame, node.label)
                XCTAssertEqual(frame.size, metrics.size(for: node.label), node.label)
            }
        }
    }

    private func makeGraph(labels: [String]) -> ControlFlowGraph {
        let ids = labels.indices.map { StableID(rawValue: "node-\($0)") }
        let nodes = labels.enumerated().map { offset, label in
            FlowNode(id: ids[offset], kind: .basicBlock, label: label, sourceOrder: offset)
        }
        let edges = zip(ids, ids.dropFirst()).map { FlowEdge(source: $0.0, target: $0.1, kind: .fallthrough) }
        return ControlFlowGraph(
            entityID: StableID(rawValue: "metrics"),
            nodes: nodes,
            edges: edges,
            entryID: ids[0],
            exitID: ids[ids.count - 1],
            errorExitID: ids[ids.count - 1]
        )
    }
}
