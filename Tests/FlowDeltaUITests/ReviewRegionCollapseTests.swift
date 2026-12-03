import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Collapse Unchanged folds unchanged regions of the Delta graph into summary nodes, which Return, a double-click,
/// the node menu or an accessibility action expand again.
@MainActor
final class ReviewRegionCollapseTests: XCTestCase {
    private static let summaryPrefix = "flow-collapse-summary:"

    func testTogglingCollapseReducesTheNodeCount() throws {
        let view = try makeView()
        let expanded = view.renderedGraphNodeCount
        let loopNodes = try loopMemberIDs(in: view)

        view.collapseUnchangedButton.performClick(nil)

        let summary = try summaryID(in: view)
        XCTAssertLessThan(view.renderedGraphNodeCount, expanded)
        XCTAssertEqual(view.renderedGraphNodeCount, expanded - loopNodes.count + 1)
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(summary))
        XCTAssertTrue(loopNodes.allSatisfy { !view.currentGraphNodeStableIDs.contains($0) })
        XCTAssertEqual(view.displayedNodeStates[summary], .retained)

        view.collapseUnchangedButton.performClick(nil)
        XCTAssertEqual(view.renderedGraphNodeCount, expanded)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))
    }

    func testASummaryIsDecoratedAndReadsAsCollapsed() throws {
        let view = try makeView()
        let loopNodes = try loopMemberIDs(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: summary))

        XCTAssertFalse(node.stackLayer.isHidden)
        XCTAssertEqual(node.badgeTexts, ["\(loopNodes.count) nodes"])
        XCTAssertEqual(node.accessibilityLabel(), "Collapsed: for loop, \(loopNodes.count) unchanged nodes")
        let decoration = try XCTUnwrap(view.decorations(for: XCTUnwrap(view.currentProjection))[StableID(
            rawValue: summary
        )])
        XCTAssertEqual(decoration.summaryCount, loopNodes.count)
        XCTAssertEqual(decoration.summaryConstruct, "for loop")
        XCTAssertEqual(node.accessibilityCustomActions()?.map(\.name), ["Expand for loop"])
    }

    func testTheAccessibilityActionExpandsAndSurvivesARestyle() throws {
        let view = try makeView()
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)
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
        let view = try makeView()
        let header = try loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)
        view.selectGraphNode(withStableID: summary)

        view.graphView.keyDown(with: Self.keyEvent("\r", code: 36))

        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(header))
        XCTAssertEqual(view.selectedGraphNodeStableID, header)
        let inner = try XCTUnwrap(view.currentGraphNodeStableIDs.first { $0.hasPrefix(Self.summaryPrefix) })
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
        let view = try makeView()
        view.overlays.regionCollapse.reducesMotion = true
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)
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
        let view = try makeView()
        let header = try loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)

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
        let view = try makeView()
        let header = try loopHeaderID(in: view)
        view.overlays.regionCollapse.reducesMotion = true
        view.setCollapsesUnchanged(true)
        var summary = try summaryID(in: view)
        XCTAssertTrue(view.expandSummary(withStableID: summary))
        XCTAssertFalse(view.graphView.hasActiveNodeAnimations(), "Reduce Motion expands without animation")

        // The selected entry would keep the loop open.
        view.graphView.selectNode(withStableID: nil)
        view.setCollapsesUnchanged(false)
        view.setCollapsesUnchanged(true)
        summary = try summaryID(in: view)
        let summaryFrame = try XCTUnwrap(view.currentLayout?.nodeFrames[StableID(rawValue: summary)])
        view.overlays.regionCollapse.reducesMotion = false
        XCTAssertTrue(view.expandSummary(withStableID: summary))

        XCTAssertTrue(view.graphView.hasActiveNodeAnimations())
        let headerView = try XCTUnwrap(view.graphView.nodeView(withStableID: header))
        let group = try XCTUnwrap(headerView.rootLayer
            .animation(forKey: "flowdelta.stagedTransition") as? CAAnimationGroup)
        let position = try XCTUnwrap(group.animations?.first as? CAKeyframeAnimation)
        let start = try XCTUnwrap(position.values?.first as? NSValue).pointValue
        XCTAssertEqual(start.x, summaryFrame.midX, accuracy: 0.5, "The region's nodes start inside the summary")
        XCTAssertEqual(start.y, summaryFrame.midY, accuracy: 0.5)
    }

    func testTheSelectionNeverCollapses() throws {
        let view = try makeView()
        let header = try loopHeaderID(in: view)
        let branch = try XCTUnwrap(view.currentGraphNodeStableIDs.first { id in
            view.graphView.nodeView(withStableID: id)?.accessibilityLabel()?.contains("item.price + item.tax") == true
        })

        view.selectGraphNode(withStableID: branch)
        view.setCollapsesUnchanged(true)
        XCTAssertEqual(view.selectedGraphNodeStableID, branch)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains { $0.hasPrefix(Self.summaryPrefix) })

        view.selectGraphNode(withStableID: header)
        view.setCollapsesUnchanged(false)
        view.setCollapsesUnchanged(true)
        XCTAssertEqual(view.selectedGraphNodeStableID, header)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(branch), "The if inside the selected loop collapses")
        XCTAssertEqual(view.currentGraphNodeStableIDs.filter { $0.hasPrefix(Self.summaryPrefix) }.count, 1)
    }

    func testExpandedRegionsCloseWhenCollapseTurnsOffOrTheFunctionChanges() throws {
        let view = try makeView()
        view.overlays.regionCollapse.reducesMotion = true
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)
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
    }

    func testStateAndPreferencesReportOnlyTheToggle() throws {
        let view = try makeView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        let before = view.state

        view.collapseUnchangedButton.performClick(nil)
        let summary = try summaryID(in: view)
        view.expandSummary(withStableID: summary)

        XCTAssertEqual(recorder.preferences, [.collapseUnchanged(true)])
        var expected = before
        expected.collapsesUnchanged = true
        expected.selectedNodeStableID = view.state.selectedNodeStableID
        XCTAssertEqual(view.state, expected, "Expanding moves the selection and changes nothing else")
        XCTAssertEqual(recorder.causes, [.user, .user])
    }

    func testASliceEmphasizesSummariesHoldingSliceMembers() throws {
        let view = try makeView()
        let start = try XCTUnwrap(view.currentGraphNodeStableIDs.first { id in
            view.graphView.nodeView(withStableID: id)?.accessibilityLabel()?.contains("var total = 0") == true
        })
        view.selectGraphNode(withStableID: start)
        view.setCollapsesUnchanged(true)
        let summary = try summaryID(in: view)

        view.setSlice(.forward)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs?.contains(summary), true)
        XCTAssertEqual(view.graphView.nodeView(withStableID: summary)?.rootLayer.opacity, 1)

        view.setSlice(.backward)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs?.contains(summary), false)
        XCTAssertLessThan(view.graphView.nodeView(withStableID: summary)?.rootLayer.opacity ?? 1, 1)
    }

    // MARK: Fixtures

    /// A review of `checkout`, whose loop is unchanged while the call after it changed.
    private func makeView() throws -> FlowDeltaReviewView {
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

    private func summaryID(in view: FlowDeltaReviewView) throws -> String {
        let summaries = view.currentGraphNodeStableIDs.filter { $0.hasPrefix(Self.summaryPrefix) }
        XCTAssertEqual(summaries.count, 1, "\(view.currentGraphNodeStableIDs)")
        return try XCTUnwrap(summaries.first)
    }

    /// The loop's delta nodes, from the analyzer's recorded regions.
    private func loopMemberIDs(in view: FlowDeltaReviewView) throws -> [String] {
        let function = try XCTUnwrap(view.currentFunction)
        let loop = try XCTUnwrap(FlowGraphCollapse.regions(of: function).first { $0.kind == .loop })
        return loop.nodeIDs.map(\.rawValue)
    }

    private func loopHeaderID(in view: FlowDeltaReviewView) throws -> String {
        let function = try XCTUnwrap(view.currentFunction)
        return try XCTUnwrap(FlowGraphCollapse.regions(of: function).first { $0.kind == .loop }?.entryID.rawValue)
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

private extension FlowDeltaReviewView {
    /// The triage rows that show a function.
    var triageRowsWithFunctions: [Int] {
        rows.indices.filter { rows[$0].entity?.function != nil }
    }
}
