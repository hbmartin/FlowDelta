import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The review's reported state names what is on screen: the source of a call, the slice and the selection.
@MainActor
final class FlowDeltaReviewStateTests: XCTestCase {
    func testWalkthroughPausesAnArmedSliceUntilItEnds() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        view.setSlice(.backward)
        view.startWalkthrough()

        XCTAssertNotNil(view.state.walkthroughStep)
        XCTAssertEqual(view.armedSliceDirection, .backward)
        XCTAssertEqual(view.sliceButton.state, .off)
        XCTAssertFalse(view.sliceButton.isEnabled)
        XCTAssertFalse(view.sliceDirectionControl.isEnabled)
        XCTAssertNil(view.state.slice)
        XCTAssertFalse(view.flowGraphView(view.graphView, perform: .toggleSlice))

        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        view.endWalkthrough()
        XCTAssertEqual(view.sliceButton.state, .on)
        XCTAssertTrue(view.sliceButton.isEnabled)
        XCTAssertTrue(view.sliceDirectionControl.isEnabled)
        XCTAssertEqual(view.state.slice, .backward)
        XCTAssertEqual(recorder.preferences, [])
    }

    func testDirectionalMenuCommandsEndTheWalkthroughAndPublishTheVisibleSlice() throws {
        let fixtures: [(FlowSliceDirection, String)] = [
            (.forward, "Forward Slice from Here"), (.backward, "Backward Slice from Here")
        ]
        for (direction, title) in fixtures {
            let view = FlowDeltaReviewView()
            let recorder = ReviewStateRecorder()
            view.delegate = recorder
            try view.display(makeShippingReport())
            view.startWalkthrough()
            XCTAssertNotNil(view.state.walkthroughStep)
            let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.last)
            let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: node))
            let command = try XCTUnwrap(menu.items.first { $0.title == title })
            recorder.events = []

            menu.performActionForItem(at: menu.index(of: command))

            XCTAssertNil(view.state.walkthroughStep)
            XCTAssertTrue(view.walkthroughBar.isHidden)
            XCTAssertEqual(view.state.selectedNodeStableID, node)
            XCTAssertEqual(view.state.slice, direction)
            let projection = try XCTUnwrap(view.currentProjection)
            let origin = StableID(rawValue: node)
            let expected = direction == .forward ? projection.forwardSlice(from: origin) : projection
                .backwardSlice(from: origin)
            XCTAssertEqual(view.emphasizedGraphNodeStableIDs, Set(expected.map(\.rawValue)))
            XCTAssertEqual(recorder.events, [.state(view.state, .user), .preference(.slice(direction))])
        }
    }

    func testWalkthroughDisablesEscapeAndFreshOrStaleClearSliceMenus() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        view.setSlice(.backward)
        let initialMenu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: node))
        let stale = try XCTUnwrap(initialMenu.items.first { $0.title == "Clear Slice" })
        let action = try XCTUnwrap(stale.action)
        view.startWalkthrough()

        let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: node))
        XCTAssertFalse(menu.items.contains { $0.title == "Clear Slice" })
        XCTAssertFalse(view.flowGraphView(view.graphView, perform: .cancel))
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: stale.target, from: stale))
        XCTAssertNotNil(view.state.walkthroughStep)
        XCTAssertNil(view.state.slice)
        XCTAssertEqual(recorder.preferences, [])

        view.endWalkthrough()
        XCTAssertEqual(view.state.selectedNodeStableID, node)
        XCTAssertEqual(view.state.slice, .backward)
        XCTAssertTrue(view.flowGraphView(view.graphView, perform: .cancel))
        XCTAssertEqual(recorder.preferences, [.slice(nil)])
    }

    func testWalkthroughKeepsSliceOriginAcrossFunctionsUntilItCanResume() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let originRow = try XCTUnwrap(view.rows.firstIndex {
            $0.entity?.function?.displayName.hasPrefix("shippingTotal") == true
        })
        view.selectTriageRow(originRow)
        let name = try XCTUnwrap(view.state.selectedFunctionName)
        let origin = try XCTUnwrap(view.sourceBackedNodeStableIDs.last)
        view.selectGraphNode(withStableID: origin)
        view.setSlice(.backward)
        let expectedEmphasis = try XCTUnwrap(view.emphasizedGraphNodeStableIDs)

        view.startWalkthrough()
        let steps = view.activeWalkthroughSteps
        let other = try XCTUnwrap(steps.firstIndex { $0.functionName != name })
        let original = try XCTUnwrap(steps.firstIndex { $0.functionName == name })
        view.showWalkthroughStep(at: other)
        view.showWalkthroughStep(at: original)
        XCTAssertNil(view.state.slice)
        view.endWalkthrough()
        XCTAssertEqual(view.state.selectedNodeStableID, origin)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs, expectedEmphasis)

        view.startWalkthrough()
        view.showWalkthroughStep(at: other)
        view.endWalkthrough()
        XCTAssertEqual(view.state.selectedFunctionName, steps[other].functionName)
        XCTAssertNil(view.state.slice)
        view.selectTriageRow(originRow)
        XCTAssertEqual(view.state.selectedNodeStableID, origin)
        XCTAssertEqual(view.state.slice, .backward)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs, expectedEmphasis)
        XCTAssertEqual(recorder.preferences, [])
    }

    func testUnresolvedSelectionInCallsPreservesTheArmForDelta() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.setSlice(.backward)
        view.setPresentation(.calls)
        view.selectGraphNode(withStableID: node)
        XCTAssertNil(view.state.selectedNodeStableID)
        XCTAssertNil(view.state.slice)

        view.setPresentation(.delta)
        view.selectGraphNode(withStableID: node)
        XCTAssertEqual(view.state.slice, .backward)
        XCTAssertEqual(recorder.preferences, [])
        view.selectGraphNode(withStableID: "unknown")
        XCTAssertNil(view.state.slice)
        XCTAssertEqual(view.sliceButton.state, .on, "The arm waits for a new selection.")
    }

    func testLeavingWalkthroughThroughTriagePreservesOriginFromEitherFunction() throws {
        let report = try makeShippingReport()
        for cause in [FlowReviewChangeCause.user, .host] {
            for stepOnOrigin in [true, false] {
                let view = FlowDeltaReviewView()
                let recorder = ReviewStateRecorder()
                view.delegate = recorder
                view.display(report)
                let originRow = try XCTUnwrap(view.rows.firstIndex {
                    $0.entity?.function?.displayName.hasPrefix("shippingTotal") == true
                })
                view.selectTriageRow(originRow)
                let originName = try XCTUnwrap(view.state.selectedFunctionName)
                let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.last)
                view.selectGraphNode(withStableID: node)
                view.setSlice(.backward)
                view.startWalkthrough()
                let step = try XCTUnwrap(view.activeWalkthroughSteps.firstIndex {
                    ($0.functionName == originName) == stepOnOrigin
                })
                view.showWalkthroughStep(at: step)
                let destination = try XCTUnwrap(view.rows.firstIndex {
                    guard let name = $0.entity?.function?.displayName else { return false }
                    return name != originName && name != view.state.selectedFunctionName
                })
                let select: (Int) -> Void = { row in
                    if cause == .host {
                        view.selectTriageRow(row)
                    } else {
                        view.tableView.selectRowIndexes([row], byExtendingSelection: false)
                    }
                }
                recorder.events = []
                select(destination)
                let ended = view.state
                XCTAssertNil(ended.walkthroughStep)
                XCTAssertNil(ended.slice)
                select(originRow)
                XCTAssertEqual(view.state.slice, .backward)
                XCTAssertEqual(view.state.selectedNodeStableID, node)
                XCTAssertEqual(recorder.events, [.state(ended, cause), .state(view.state, cause)])
            }
        }
    }

    func testDonePreservesTheCurrentSelectionWithoutAUsableSavedNode() throws {
        for saved in [nil, "stale-node"] as [String?] {
            let view = FlowDeltaReviewView()
            let recorder = ReviewStateRecorder()
            view.delegate = recorder
            try view.display(makeShippingReport())
            let name = try XCTUnwrap(view.state.selectedFunctionName)
            XCTAssertNil(view.state.selectedNodeStableID)
            view.setSlice(.backward)
            view.startWalkthrough()
            let step = try XCTUnwrap(view.activeWalkthroughSteps.firstIndex {
                $0.functionName == name && !$0.nodeIDs.isEmpty
            })
            view.showWalkthroughStep(at: step)
            view.sliceArm?.selection = .paused(saved)
            let node = try XCTUnwrap(view.state.selectedNodeStableID)
            let highlight = view.sourceView.textView.selectedRange()
            XCTAssertGreaterThan(highlight.length, 0)
            recorder.events = []

            view.walkthroughDoneButton.performClick(nil)
            XCTAssertEqual(view.state.selectedNodeStableID, node)
            XCTAssertEqual(view.sourceView.textView.selectedRange(), highlight)
            XCTAssertEqual(view.state.slice, .backward)
            XCTAssertEqual(recorder.events, [.state(view.state, .user)])
        }
    }

    func testReentrantPreferenceCallbackPreservesTheUsersStateAndCause() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        recorder.events = []
        recorder.onPreference = { view, _ in view.setNoise(.hideCosmetic) }

        view.modeControl.selectedSegment = FlowReviewPresentation.calls.rawValue
        view.reviewModeChanged(view.modeControl)

        let host = view.state
        var user = host
        user.noise = .showAll
        XCTAssertEqual(recorder.events, [
            .state(user, .user), .preference(.presentation(.calls)), .state(host, .host)
        ])
        XCTAssertEqual(host.noise, .hideCosmetic)
    }

    func testRegroupingAndNoisePreserveAnActiveSlice() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        view.setSlice(.backward)
        recorder.events = []

        view.groupCheckbox.performClick(nil)
        let grouped = view.state
        XCTAssertEqual(grouped.selectedNodeStableID, node)
        XCTAssertEqual(grouped.slice, .backward)
        XCTAssertEqual(recorder.events, [.state(grouped, .user), .preference(.groupByConcern(true))])

        recorder.events = []
        try view.noisePopUp.selectItem(at: XCTUnwrap(FlowNoisePolicy.allCases.firstIndex(of: .hideCosmetic)))
        view.noisePopUpChanged(view.noisePopUp)
        XCTAssertEqual(view.state.selectedNodeStableID, node)
        XCTAssertEqual(view.state.slice, .backward)
        XCTAssertEqual(recorder.events, [.state(view.state, .user), .preference(.noise(.hideCosmetic))])
    }

    func testArmedSliceSurvivesPresentationChangesAndCanBeClearedWithoutSelection() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())

        view.sliceDirectionControl.selectedSegment = FlowSliceDirection.backward.rawValue
        view.sliceDirectionChanged(view.sliceDirectionControl)
        XCTAssertEqual(recorder.preferences, [])
        view.sliceButton.performClick(nil)
        XCTAssertEqual(recorder.preferences, [.slice(.backward)])
        for presentation: FlowReviewPresentation in [.calls, .beforeAfter] {
            view.setPresentation(presentation)
            XCTAssertFalse(view.sliceButton.isEnabled)
            XCTAssertFalse(view.sliceDirectionControl.isEnabled)
            XCTAssertEqual(view.sliceButton.state, .off)
            XCTAssertNil(view.state.slice)
            view.toggleSlice(view.sliceButton)
        }
        view.setPresentation(.delta)
        XCTAssertEqual(view.sliceButton.state, .on)
        XCTAssertEqual(view.preferredSliceDirection, .backward)
        XCTAssertNil(view.state.selectedNodeStableID)
        XCTAssertTrue(view.flowGraphView(view.graphView, perform: .cancel))
        XCTAssertEqual(view.sliceButton.state, .off)

        view.sliceButton.performClick(nil)
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: node))
        let clear = try XCTUnwrap(menu.items.first { $0.title == "Clear Slice" })
        XCTAssertNil(view.state.selectedNodeStableID)
        view.performNodeCommand(clear)
        XCTAssertEqual(recorder.preferences, [.slice(.backward), .slice(nil), .slice(.backward), .slice(nil)])
    }

    func testNonCallableRowsClearSliceAndDeltaAcceptsCurrentSourceNodeIDs() throws {
        let view = FlowDeltaReviewView()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let projection = try XCTUnwrap(view.currentProjection)
        let node = try XCTUnwrap(projection.nodeDeltas.values.first {
            $0.state == .modified && $0.old != nil && $0.new != nil
        })
        for side in [node.old, node.new] {
            let original = try XCTUnwrap(side)
            view.selectGraphNode(withStableID: original.id.rawValue)
            XCTAssertEqual(view.state.selectedNodeStableID, node.id.rawValue)
        }
        view.setSlice(.forward)
        let nonCallable = try XCTUnwrap(view.nonCallableTriageRows.first)
        view.selectTriageRow(nonCallable)
        for presentation in FlowReviewPresentation.allCases {
            view.setPresentation(presentation)
            XCTAssertFalse(view.sliceButton.isEnabled)
            XCTAssertEqual(view.sliceButton.state, .off)
            view.toggleSlice(view.sliceButton)
            XCTAssertNil(view.state.slice)
        }
        XCTAssertEqual(recorder.preferences, [])
    }

    func testExplicitSliceChoicesReportIntentWithoutASelectedNode() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let slice = try XCTUnwrap(view.descendants(of: NSButton.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Slice"
        })
        let direction = try XCTUnwrap(view.descendants(of: NSSegmentedControl.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.SliceDirection"
        })

        slice.performClick(nil)
        direction.selectedSegment = 1
        let changeDirection = try XCTUnwrap(direction.action)
        XCTAssertTrue(NSApplication.shared.sendAction(changeDirection, to: direction.target, from: direction))
        XCTAssertNil(view.state.slice)
        XCTAssertEqual(recorder.preferences, [.slice(.forward), .slice(.backward)])

        view.startWalkthrough()
        view.endWalkthrough()
        view.setSlice(.backward)
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        XCTAssertEqual(view.state.slice, .backward)
        XCTAssertEqual(recorder.preferences, [.slice(.forward), .slice(.backward)])

        slice.performClick(nil)
        XCTAssertNil(view.state.slice)
        XCTAssertEqual(recorder.preferences, [.slice(.forward), .slice(.backward), .slice(nil)])
    }

    func testNavigationDoesNotReportPresentationAndOnlyExplicitControlsReportPreferences() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        let presentation = try XCTUnwrap(view.descendants(of: NSSegmentedControl.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Presentation"
        })
        let walkthrough = try XCTUnwrap(view.descendants(of: NSButton.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Walkthrough"
        })
        let grouping = try XCTUnwrap(view.descendants(of: NSButton.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.GroupByConcern"
        })

        presentation.selectedSegment = FlowReviewPresentation.calls.rawValue
        let changePresentation = try XCTUnwrap(presentation.action)
        XCTAssertTrue(NSApplication.shared.sendAction(changePresentation, to: presentation.target, from: presentation))
        walkthrough.performClick(nil)
        XCTAssertEqual(view.state.presentation, .delta)
        XCTAssertEqual(recorder.preferences, [.presentation(.calls)])
        grouping.performClick(nil)
        XCTAssertEqual(recorder.preferences, [.presentation(.calls), .groupByConcern(true)])
    }

    func testRemovedCallNodesShowTheBaseSource() throws {
        let original = try makeShippingReport()
        let function = try XCTUnwrap(original.functionDeltas.first { $0.displayName.contains("shippingTotal") })
        let comparison = try XCTUnwrap(original.files.first { $0.path == function.path }?.comparison)
        let old = try XCTUnwrap(comparison.old)
        let new = try XCTUnwrap(comparison.new)
        XCTAssertNotEqual(old.text, new.text)
        let root = CallGraphNode(
            id: StableID(namespace: "test-call", components: ["root"]),
            name: function.displayName,
            path: function.path,
            range: function.nodes.compactMap { $0.new?.sourceRanges.first }.first,
            state: .modified
        )
        let removed = CallGraphNode(
            id: StableID(namespace: "test-call", components: ["removed"]),
            name: "legacyDiscount",
            path: function.path,
            range: function.nodes.compactMap { $0.old?.sourceRanges.last }.last,
            state: .removed
        )
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(replacingCallGraph(in: original, with: CallGraph(
            nodes: [root, removed],
            edges: [CallGraphEdge(caller: root.id, callee: removed.id, state: .removed)]
        )))
        view.setPresentation(.calls)
        let source = try XCTUnwrap(view.descendants(of: FlowSourceView.self).first)

        view.selectGraphNode(withStableID: removed.id.rawValue)
        XCTAssertEqual(source.textView.string, old.text, "A removed function's range belongs to the base")
        XCTAssertEqual(source.displayedTitle, "Base call source")
        view.selectGraphNode(withStableID: root.id.rawValue)
        XCTAssertEqual(source.textView.string, new.text)
        XCTAssertEqual(source.displayedTitle, "Call source")
    }

    func testTheReportedSliceIsTheSliceOnScreen() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())

        view.setSlice(.forward)
        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertNil(view.state.slice, "Without a selected node no slice is drawn")
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        XCTAssertNotNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertEqual(view.state.slice, .forward)
        XCTAssertEqual(recorder.states.last?.slice, .forward)

        view.setPresentation(.calls)
        view.setSlice(.backward)
        XCTAssertNil(view.state.slice, "Calls draw no slice")
        XCTAssertNil(recorder.states.last?.slice)
        let slice = try XCTUnwrap(view.descendants(of: NSButton.self).first { $0.title == "Slice" })
        XCTAssertEqual(slice.state, .off)
        view.setPresentation(.delta)
        view.setSlice(nil)
        XCTAssertNil(view.state.slice)
    }

    func testBeforeAfterSelectionsInEitherGraphAreTheReviewSelection() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        try view.display(makeShippingReport())
        view.setPresentation(.beforeAfter)
        let graphs = view.descendants(of: FlowGraphView.self)
        let base = try XCTUnwrap(graphs.first { $0.accessibilityIdentifier() == "FlowDelta.Review.Graph" })
        let target = try XCTUnwrap(graphs.first { $0.accessibilityIdentifier() == "FlowDelta.Review.ComparisonGraph" })

        base.keyDown(with: Self.keyEvent(Self.functionKey(NSEndFunctionKey), code: 119))
        let baseNode = try XCTUnwrap(base.selectedStableID)
        XCTAssertEqual(view.state.selectedNodeStableID, baseNode)
        target.keyDown(with: Self.keyEvent(Self.functionKey(NSHomeFunctionKey), code: 115))
        let targetNode = try XCTUnwrap(target.selectedStableID)
        XCTAssertNotEqual(targetNode, baseNode)
        XCTAssertEqual(view.state.selectedNodeStableID, targetNode)
        XCTAssertEqual(recorder.states.last?.selectedNodeStableID, targetNode)
        XCTAssertEqual(recorder.causes.last, .user)
        XCTAssertNil(base.selectedStableID, "One node is selected across the pair")

        view.setPresentation(.delta)
        XCTAssertNil(target.selectedStableID, "Hiding the target graph clears its selection")
        XCTAssertNil(view.state.selectedNodeStableID)
    }

    func testTriageNamesARemovedEntityByItsBaseDeclaration() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        let table = try XCTUnwrap(view.descendants(of: NSTableView.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Triage"
        })
        let change = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "change" })
        let name = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue != "change" })
        let rows: [[String]] = (0 ..< view.numberOfRows(in: table)).map { row in
            [change, name].map { column -> String in
                let cell = view.tableView(table, viewFor: column, row: row) as? NSTableCellView
                return cell?.textField?.stringValue ?? ""
            }
        }
        let removed = try XCTUnwrap(rows.first { $0.first == "Removed" }, "\(rows)")
        XCTAssertTrue(
            removed[1].contains("legacyDiscount"),
            "A removed entity has no new side, so it is named by its base: \(removed)"
        )
    }
}
