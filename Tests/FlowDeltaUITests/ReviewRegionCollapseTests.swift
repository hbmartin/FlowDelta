import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Collapse Unchanged folds unchanged regions of the Delta graph into summary nodes, which Return, a double-click,
/// the node menu or an accessibility action expand again.
@MainActor
final class ReviewRegionCollapseTests: XCTestCase {
    private typealias Review = RegionCollapseReview

    func testTogglingCollapseReducesTheNodeCount() throws {
        let view = try Review.makeView()
        let expanded = view.renderedGraphNodeCount
        let loopNodes = try Review.loopMemberIDs(in: view)

        view.collapseUnchangedButton.performClick(nil)

        let summary = try Review.summaryID(in: view)
        XCTAssertLessThan(view.renderedGraphNodeCount, expanded)
        XCTAssertEqual(view.renderedGraphNodeCount, expanded - loopNodes.count + 1)
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary))
        XCTAssertTrue(loopNodes.allSatisfy { !view.currentGraphNodeStableIDs.contains($0) })
        XCTAssertEqual(view.displayedNodeStates[summary], .retained)

        view.collapseUnchangedButton.performClick(nil)
        XCTAssertEqual(view.renderedGraphNodeCount, expanded)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))

        view.reducesMotionOverride = false
        view.graphView.scheduleAnimationCleanup = { _, cleanup in cleanup() }
        view.collapseUnchangedButton.performClick(nil)
        XCTAssertTrue(view.graphView.hasActiveNodeAnimations(), "Without Reduce Motion the toggle animates")
        XCTAssertEqual(view.renderedGraphNodeCount, expanded - loopNodes.count + 1)
    }

    func testASummaryIsDecoratedAndReadsAsCollapsed() throws {
        let view = try Review.makeView()
        let loopNodes = try Review.loopMemberIDs(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: summary))

        XCTAssertFalse(node.stackLayer.isHidden)
        XCTAssertEqual(node.badgeTexts, ["\(loopNodes.count) nodes"])
        XCTAssertEqual(view.overlays.regionCollapse.summaries[StableID(rawValue: summary)]?.label, "for \u{2026}")
        XCTAssertEqual(node.accessibilityLabel(), "Collapsed: for loop, \(loopNodes.count) unchanged nodes")
        let decoration = try XCTUnwrap(view.decorations(for: XCTUnwrap(view.currentProjection))[StableID(
            rawValue: summary
        )])
        XCTAssertEqual(decoration.summaryCount, loopNodes.count)
        XCTAssertEqual(decoration.summaryConstruct, "for loop")
        XCTAssertEqual(node.accessibilityCustomActions()?.map(\.name), ["Expand for loop"])
    }

    /// The count sits inside the summary's card, under its label, rather than on the card's border.
    func testASummaryDrawsItsCountInsideTheCardUnderItsLabel() throws {
        let view = try Review.makeView()
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: summary))
        let caption = try XCTUnwrap(node.badgeLayers.first { $0.name == "badge:summary" })

        XCTAssertTrue(
            node.rootLayer.bounds.insetBy(dx: 2, dy: 2).contains(caption.frame),
            "\(caption.frame) is inside \(node.rootLayer.bounds)"
        )
        XCTAssertFalse(caption.frame.intersects(node.labelLayer.frame), "The count clears the label")
        XCTAssertGreaterThan(caption.frame.midY, node.labelLayer.frame.midY, "The count is under the label")
        let plain = FlowNodeMetrics.shared.size(for: "for \u{2026}")
        XCTAssertGreaterThan(node.frame.height, plain.height, "The card is taller to hold the count")
        XCTAssertEqual(node.frame.width, plain.width)
    }

    func testACallerSizedSummaryKeepsAllThreeLabelLines() throws {
        let id = StableID(rawValue: "custom-summary")
        let label = "First line\nSecond line\nThird line"
        let summary = FlowNode(id: id, kind: .basicBlock, label: label, sourceOrder: 0)
        let view = FlowNodeView(stableID: id)
        view.frame = NSRect(x: 0, y: 0, width: 180, height: 64)
        view.configure(
            node: summary,
            decoration: FlowNodeDecoration(state: .retained, summaryCount: 3),
            palette: FlowPalette.resolved(for: view.effectiveAppearance)
        )
        view.layoutLayers()

        XCTAssertEqual(view.labelLayer.string as? String, label)
        let caption = try XCTUnwrap(view.badgeLayers.first { $0.name == "badge:summary" })
        XCTAssertEqual(caption.position.y, view.bounds.maxY)
        XCTAssertFalse(caption.frame.intersects(view.labelLayer.frame))
    }

    func testTheAccessibilityActionExpandsAndSurvivesARestyle() throws {
        let view = try Review.makeView()
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: summary))
        let label = node.accessibilityLabel()

        let other = try XCTUnwrap(view.currentGraphNodeStableIDs.first { $0 != summary })
        view.selectGraphNode(withStableID: other)
        view.graphView.appearance = NSAppearance(named: .darkAqua)
        view.graphView.viewDidChangeEffectiveAppearance()

        XCTAssertEqual(node.accessibilityLabel(), label)
        let action = try XCTUnwrap(node.accessibilityCustomActions()?.first)
        XCTAssertEqual(action.handler?(), true)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))
    }

    func testReturnExpandsTheSelectedSummaryAndSelectsItsEntry() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        view.selectGraphNode(withStableID: summary)

        view.graphView.keyDown(with: Self.keyEvent("\r", code: 36))

        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(header))
        XCTAssertEqual(view.selectedGraphNodeStableID, header)
        let inner = try Review.summaryID(in: view)
        XCTAssertEqual(
            view.graphView.nodeView(withStableID: inner)?.accessibilityLabel(),
            "Collapsed: if statement, 3 unchanged nodes",
            "Expanding the loop lets the if inside it collapse on its own"
        )

        view.selectGraphNode(withStableID: header)
        view.graphView.keyDown(with: Self.keyEvent("\r", code: 36))
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(inner), "Return on another node shows its source")
    }

    func testADoubleClickExpandsASummaryAndASingleClickOnlySelectsIt() throws {
        let view = try Review.makeView()
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: summary))
        let point = CGPoint(x: node.frame.midX, y: node.frame.midY)
        let recognizer = try XCTUnwrap(view.graphView.gestureRecognizers.compactMap {
            $0 as? NSClickGestureRecognizer
        }.first)
        XCTAssertEqual(recognizer.numberOfClicksRequired, 2)
        XCTAssertFalse(recognizer.delaysPrimaryMouseButtonEvents, "Single clicks reach the nodes at once")
        XCTAssertEqual(view.summaryStableID(at: point), summary)

        try node.mouseDown(with: mouseDown(at: node.convert(point, from: view.graphView), clickCount: 1))
        XCTAssertEqual(view.selectedGraphNodeStableID, summary, "A single click selects the summary")
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary), "A single click does not expand it")

        view.graphDoubleClicked(StubClickRecognizer(location: CGPoint(x: 1, y: 1), state: .ended))
        XCTAssertTrue(
            view.currentGraphNodeStableIDs.contains(summary),
            "A double-click away from summaries does nothing"
        )
        view.graphDoubleClicked(StubClickRecognizer(location: point, state: .began))
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary), "Only a finished double-click counts")
        view.graphDoubleClicked(StubClickRecognizer(location: point, state: .ended))
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary), "A double-click expands it")
    }

    func testTheMenuExpandsASummaryAndCollapsesTheRegionAgain() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)

        let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: summary))
        let expand = try XCTUnwrap(menu.items.firstIndex { item in
            item.identifier?.rawValue == "FlowDelta.Review.NodeMenu.expandRegion"
        })
        XCTAssertEqual(menu.items[expand].title, "Expand Region")
        XCTAssertNil(menu.items.first { $0.identifier?.rawValue == "FlowDelta.Review.NodeMenu.collapseRegion" })
        menu.performActionForItem(at: expand)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))

        let headerMenu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: header))
        let collapse = try XCTUnwrap(headerMenu.items.firstIndex { item in
            item.identifier?.rawValue == "FlowDelta.Review.NodeMenu.collapseRegion"
        })
        XCTAssertNil(headerMenu.items.first { $0.identifier?.rawValue == "FlowDelta.Review.NodeMenu.expandRegion" })
        headerMenu.performActionForItem(at: collapse)
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary))
        XCTAssertEqual(view.selectedGraphNodeStableID, summary)
        XCTAssertNil(
            view.contextMenu(forNodeWithStableID: summary)?.items
                .first { $0.identifier?.rawValue == "FlowDelta.Review.NodeMenu.collapseRegion" }
        )
    }

    func testExpandingAnimatesFromTheSummaryUnlessReduceMotionIsOn() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        var summary = try Review.summaryID(in: view)
        XCTAssertTrue(view.expandSummary(withStableID: summary))
        XCTAssertFalse(view.graphView.hasActiveNodeAnimations(), "Reduce Motion expands without animation")

        // The selected entry would keep the loop open.
        view.graphView.selectNode(withStableID: nil)
        view.setCollapsesUnchanged(false)
        view.setCollapsesUnchanged(true)
        summary = try Review.summaryID(in: view)
        let summaryFrame = try XCTUnwrap(view.currentLayout?.nodeFrames[StableID(rawValue: summary)])
        let collapsedEdges = try Set(XCTUnwrap(view.currentProjection).graph.edges.map {
            FlowGraphView.edgeLayerName($0.id)
        })
        view.reducesMotionOverride = false
        view.graphView.scheduleAnimationCleanup = { _, _ in }
        XCTAssertTrue(view.expandSummary(withStableID: summary))

        XCTAssertTrue(view.graphView.hasActiveNodeAnimations())
        let headerView = try XCTUnwrap(view.graphView.nodeView(withStableID: header))
        let group = try XCTUnwrap(headerView.rootLayer
            .animation(forKey: FlowGraphView.transitionAnimationKey) as? CAAnimationGroup)
        let position = try XCTUnwrap(group.animations?.first as? CAKeyframeAnimation)
        let start = try XCTUnwrap(position.values?.first as? NSValue).pointValue
        XCTAssertEqual(start.x, summaryFrame.midX, accuracy: 0.5, "The region's nodes start inside the summary")
        XCTAssertEqual(start.y, summaryFrame.midY, accuracy: 0.5)
        XCTAssertTrue(
            try edgeLayers(in: view.graphView).contains { Set($0.compactMap(\.name)) == collapsedEdges },
            "The edges fade from the collapsed graph's, so none blink out as the expansion starts"
        )

        view.reducesMotionOverride = true
        XCTAssertTrue(view.collapseExpandedRegion(containing: header))
        XCTAssertFalse(view.graphView.hasActiveNodeAnimations(), "A display without motion ends the expansion")
        XCTAssertEqual(view.renderedGraphNodeCount, view.currentGraphNodeStableIDs.count)
        XCTAssertEqual(try edgeLayers(in: view.graphView).count, 1)
    }

    func testTheSelectionNeverCollapses() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        let branch = try Review.nodeID(labeled: "item.price + item.tax", in: view).rawValue

        view.selectGraphNode(withStableID: branch)
        view.setCollapsesUnchanged(true)
        XCTAssertEqual(view.selectedGraphNodeStableID, branch)
        XCTAssertEqual(Review.summaryIDs(in: view), [])

        view.selectGraphNode(withStableID: header)
        view.setCollapsesUnchanged(false)
        view.setCollapsesUnchanged(true)
        XCTAssertEqual(view.selectedGraphNodeStableID, header)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(branch), "The if inside the selected loop collapses")
        XCTAssertEqual(Review.summaryIDs(in: view).count, 1)
    }

    func testExpandedRegionsCloseWhenCollapseTurnsOffOrTheFunctionChanges() throws {
        let view = try Review.makeView()
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        view.expandSummary(withStableID: summary)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))

        view.setPresentation(.beforeAfter)
        view.setPresentation(.delta)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary), "Expanded regions stay open for the function")

        view.setCollapsesUnchanged(false)
        view.setCollapsesUnchanged(true)
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary), "Turning collapse off forgets expansions")

        view.expandSummary(withStableID: summary)
        let row = try XCTUnwrap(view.triageRowsWithFunctions.first { $0 != view.tableView.selectedRow })
        let current = view.tableView.selectedRow
        view.selectTriageRow(row)
        view.selectTriageRow(current)
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary), "Another function forgets expansions")

        view.expandSummary(withStableID: summary)
        view.setPresentation(.beforeAfter)
        view.selectTriageRow(row)
        view.selectTriageRow(current)
        view.setPresentation(.delta)
        XCTAssertTrue(
            view.currentGraphNodeStableIDs.contains(summary),
            "Another function shown outside Delta forgets them too"
        )
    }

    func testStateAndPreferencesReportOnlyTheToggle() throws {
        let view = try Review.makeView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        let before = view.state

        view.collapseUnchangedButton.performClick(nil)
        let summary = try Review.summaryID(in: view)
        view.expandSummary(withStableID: summary)

        XCTAssertEqual(recorder.preferences, [.collapseUnchanged(true)])
        var expected = before
        expected.collapsesUnchanged = true
        expected.selectedNodeStableID = view.state.selectedNodeStableID
        XCTAssertEqual(view.state, expected, "Expanding moves the selection and changes nothing else")
        XCTAssertEqual(recorder.causes, [.user, .user])
    }

    func testASliceEmphasizesSummariesHoldingSliceMembers() throws {
        let view = try Review.makeView()
        let start = try Review.nodeID(labeled: "var total = 0", in: view).rawValue
        view.selectGraphNode(withStableID: start)
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)

        view.setSlice(.forward)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs?.contains(summary), true)
        XCTAssertEqual(view.graphView.nodeView(withStableID: summary)?.isDimmed, false)

        view.setSlice(.backward)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs?.contains(summary), false)
        XCTAssertEqual(view.graphView.nodeView(withStableID: summary)?.isDimmed, true)
    }

    // MARK: Helpers

    /// The edge layers of each edge container the graph draws, the current one and any still fading out.
    private func edgeLayers(in graph: FlowGraphView) throws -> [[CALayer]] {
        let nodeLayers = graph.subviews.compactMap(\.layer)
        return try XCTUnwrap(graph.layer?.sublayers)
            .filter { layer in !nodeLayers.contains { $0 === layer } }
            .map { $0.sublayers ?? [] }
    }

    private func mouseDown(at point: CGPoint, clickCount: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: 1
        ))
    }
}

/// A click recognizer that reports a fixed location and state, as AppKit's would after a double-click.
private final class StubClickRecognizer: NSClickGestureRecognizer {
    private let fixedLocation: CGPoint
    private let fixedState: NSGestureRecognizer.State

    init(location: CGPoint, state: NSGestureRecognizer.State) {
        fixedLocation = location
        fixedState = state
        super.init(target: nil, action: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var state: NSGestureRecognizer.State {
        get { fixedState }
        set {}
    }

    override func location(in _: NSView?) -> NSPoint {
        fixedLocation
    }
}
