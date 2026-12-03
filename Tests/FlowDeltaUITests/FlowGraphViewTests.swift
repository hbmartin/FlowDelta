import AppKit
import FlowDeltaCore
import FlowDeltaLayout
@testable import FlowDeltaUI
import XCTest

@MainActor
final class FlowGraphViewTests: XCTestCase {
    func testThirtyNodeGraphRendersIntoCALayerScene() throws {
        let graph = makeGraph(nodeCount: 30)
        let result = DominatorAnchoredLayout().layout(graph: graph)
        let view = FlowGraphView(frame: CGRect(origin: .zero, size: result.contentSize))
        view.display(graph: graph, layout: result)
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(view.renderedNodeCount, 30)
        XCTAssertEqual(view.renderedEdgeCount, 31)
        XCTAssertEqual(view.frame.size, result.contentSize)
        XCTAssertEqual(view.subviews.count { $0.isAccessibilityElement() }, 30)

        view.selectNode(withStableID: graph.nodes[4].id.rawValue)
        XCTAssertEqual(view.selectedStableID, graph.nodes[4].id.rawValue)

        let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        XCTAssertNotNil(representation)
        if let representation {
            view.cacheDisplay(in: view.bounds, to: representation)
            XCTAssertGreaterThan(representation.pixelsWide, 0)
            XCTAssertGreaterThan(representation.pixelsHigh, 0)
            if let outputPath = ProcessInfo.processInfo.environment["FLOWDELTA_M0_SCREENSHOT_PATH"],
               let data = representation.representation(using: .png, properties: [:])
            {
                try data.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
            }
        }
    }

    func testChangedGraphInstallsStagedCoreAnimations() {
        let oldGraph = makeGraph(nodeCount: 5)
        let newGraph = makeGraph(nodeCount: 6)
        let layout = DominatorAnchoredLayout()
        let oldResult = layout.layout(graph: oldGraph)
        let newResult = layout.layout(graph: newGraph)
        let view = FlowGraphView(frame: CGRect(origin: .zero, size: oldResult.contentSize))
        view.display(graph: oldGraph, layout: oldResult)
        view.display(graph: newGraph, layout: newResult, animated: true)

        XCTAssertTrue(view.hasActiveNodeAnimations())
    }

    func testADisplayWithoutAnimationCancelsTheTransitionsInFlight() throws {
        let wide = makeGraph(nodeCount: 4)
        let narrow = makeGraph(nodeCount: 3)
        let engine = DominatorAnchoredLayout()
        let view = FlowGraphView(frame: CGRect(origin: .zero, size: engine.layout(graph: wide).contentSize))
        var cleanup: [@MainActor () -> Void] = []
        view.scheduleAnimationCleanup = { _, complete in cleanup.append(complete) }
        view.display(graph: wide, layout: engine.layout(graph: wide))
        view.display(graph: narrow, layout: engine.layout(graph: narrow), animated: true)
        view.display(graph: wide, layout: engine.layout(graph: wide), animated: true)
        view.display(graph: narrow, layout: engine.layout(graph: narrow), animated: true)
        XCTAssertTrue(view.hasActiveNodeAnimations())
        XCTAssertEqual(try edgeContainerCount(in: view), 4, "Each transition fades the edges it replaced")

        view.display(graph: wide, layout: engine.layout(graph: wide))

        XCTAssertFalse(view.hasActiveNodeAnimations(), "Nodes stand at once where the new layout puts them")
        XCTAssertEqual(try edgeContainerCount(in: view), 1, "Only the new edges are drawn")
        XCTAssertEqual(view.renderedStableIDs, wide.nodes.map(\.id.rawValue).sorted())
        for complete in cleanup {
            complete()
        }
        XCTAssertEqual(view.renderedStableIDs, wide.nodes.map(\.id.rawValue).sorted(), "Late cleanups change nothing")
        XCTAssertEqual(try edgeContainerCount(in: view), 1)
    }

    /// The layers of the canvas that hold edges: every sublayer but the nodes'.
    private func edgeContainerCount(in view: FlowGraphView) throws -> Int {
        let nodeLayers = view.subviews.compactMap(\.layer)
        return try XCTUnwrap(view.layer?.sublayers).count { layer in !nodeLayers.contains { $0 === layer } }
    }

    func testAnimatedTransitionRejectsOutgoingNodesAndKeepsReturningNodes() {
        let wide = makeGraph(nodeCount: 4)
        let narrow = makeGraph(nodeCount: 3)
        let engine = DominatorAnchoredLayout()
        let wideLayout = engine.layout(graph: wide)
        let narrowLayout = engine.layout(graph: narrow)
        let review = FlowDeltaReviewView(frame: CGRect(origin: .zero, size: wideLayout.contentSize))
        let graph = review.graphView
        graph.display(graph: wide, layout: wideLayout)
        review.selectGraphNode(withStableID: "node-3")
        XCTAssertEqual(review.state.selectedNodeStableID, "node-3")

        graph.display(graph: narrow, layout: narrowLayout, animated: true, duration: 0)
        XCTAssertTrue(graph.renderedStableIDs.contains("node-3"), "The outgoing view is kept for animation")
        XCTAssertNil(review.state.selectedNodeStableID)
        review.selectGraphNode(withStableID: "node-3")
        XCTAssertNil(review.state.selectedNodeStableID)
        flushAnimationCleanup()
        XCTAssertFalse(graph.renderedStableIDs.contains("node-3"))
        XCTAssertNil(review.state.selectedNodeStableID)

        graph.display(graph: wide, layout: wideLayout)
        graph.display(graph: narrow, layout: narrowLayout, animated: true, duration: 0)
        graph.display(graph: wide, layout: wideLayout, animated: true, duration: 0)
        review.selectGraphNode(withStableID: "node-3")
        flushAnimationCleanup()
        XCTAssertEqual(review.state.selectedNodeStableID, "node-3")
        XCTAssertTrue(graph.renderedStableIDs.contains("node-3"))
    }

    func testAnOlderCleanupDoesNotCutASecondExitShort() {
        let wide = makeGraph(nodeCount: 4)
        let narrow = makeGraph(nodeCount: 3)
        let engine = DominatorAnchoredLayout()
        let wideLayout = engine.layout(graph: wide)
        let narrowLayout = engine.layout(graph: narrow)
        let graph = FlowGraphView()
        var cleanup: [@MainActor () -> Void] = []
        graph.scheduleAnimationCleanup = { _, complete in cleanup.append(complete) }
        graph.display(graph: wide, layout: wideLayout)
        graph.display(graph: narrow, layout: narrowLayout, animated: true)
        graph.display(graph: wide, layout: wideLayout, animated: true)
        graph.display(graph: narrow, layout: narrowLayout, animated: true)

        XCTAssertEqual(cleanup.count, 3)
        cleanup.first?()
        XCTAssertTrue(graph.renderedStableIDs.contains("node-3"))
        XCTAssertFalse(graph.containsNode(withStableID: "node-3"))
        cleanup.last?()
        XCTAssertFalse(graph.renderedStableIDs.contains("node-3"))
    }

    private func flushAnimationCleanup() {
        let cleanup = expectation(description: "Scheduled animation cleanup")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            cleanup.fulfill()
        }
        wait(for: [cleanup], timeout: 2)
    }

    func testFocusSelectsAVisibleNodeWhenTheSelectionLeftTheGraph() throws {
        let engine = DominatorAnchoredLayout()
        let wide = makeGraph(nodeCount: 4)
        let narrow = makeGraph(nodeCount: 3)
        let view = FlowGraphView(frame: CGRect(origin: .zero, size: engine.layout(graph: wide).contentSize))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.contentView?.addSubview(view)
        view.display(graph: wide, layout: engine.layout(graph: wide))
        view.selectNode(withStableID: "node-3")
        view.display(graph: narrow, layout: engine.layout(graph: narrow))
        XCTAssertFalse(view.renderedStableIDs.contains("node-3"))

        XCTAssertTrue(window.makeFirstResponder(view))
        let selected = try XCTUnwrap(view.selectedStableID)
        XCTAssertTrue(view.renderedStableIDs.contains(selected), selected)
        XCTAssertNotEqual(view.focusRingMaskBounds, view.bounds)

        XCTAssertTrue(window.makeFirstResponder(nil))
        view.selectNode(withStableID: "node-1")
        XCTAssertTrue(window.makeFirstResponder(view))
        XCTAssertEqual(view.selectedStableID, "node-1", "A selection still on screen is kept")
    }

    private func makeGraph(nodeCount: Int) -> ControlFlowGraph {
        let ids = (0 ..< nodeCount).map { StableID(rawValue: "node-\($0)") }
        let nodes = ids.enumerated().map { offset, id in
            FlowNode(
                id: id,
                kind: offset == 0 ? .entry : (offset == nodeCount - 1 ? .exit : .basicBlock),
                label: "Node \(offset)",
                sourceOrder: offset
            )
        }
        var edges = zip(ids, ids.dropFirst()).map {
            FlowEdge(source: $0.0, target: $0.1, kind: .fallthrough)
        }
        if nodeCount == 30 {
            edges.removeAll {
                ($0.source == ids[1] && $0.target == ids[2])
                    || ($0.source == ids[2] && $0.target == ids[3])
            }
            edges.append(FlowEdge(source: ids[1], target: ids[2], kind: .conditionTrue, label: "true"))
            edges.append(FlowEdge(source: ids[1], target: ids[3], kind: .conditionFalse, label: "false"))
            edges.append(FlowEdge(source: ids[2], target: ids[4], kind: .fallthrough))
            edges.append(FlowEdge(source: ids[10], target: ids[4], kind: .loopBack, label: "repeat"))
        }
        return ControlFlowGraph(
            entityID: StableID(rawValue: "entity-\(nodeCount)"),
            nodes: nodes,
            edges: edges,
            entryID: ids[0],
            exitID: ids[nodeCount - 1],
            errorExitID: ids[nodeCount - 1]
        )
    }
}
