import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaLayout
@testable import FlowDeltaUI
import XCTest

/// The Paths pop-up lists the displayed function's changed paths; choosing one emphasizes its nodes and edges on
/// Delta, clears any slice, and is reported and restored as `highlightedPathID`.
@MainActor
final class ReviewPathOverlayTests: XCTestCase {
    // MARK: The pop-up

    func testThePathsPopUpListsTheDisplayedFunctionsChangedPaths() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        let paths = try displayedPaths(of: view, in: report)

        XCTAssertTrue(view.pathsPopUp.isEnabled)
        XCTAssertEqual(view.pathsPopUp.itemTitles.prefix(2), ["Paths", ""], "A none item, then a separator")
        XCTAssertEqual(view.pathsPopUp.itemTitles.dropFirst(2).count, paths.count)
        XCTAssertEqual(view.pathsPopUp.itemTitles[2], "+ guard !items.isEmpty else → return 0")
        for (item, change) in zip(view.pathsPopUp.itemArray.dropFirst(2), paths) {
            XCTAssertEqual(item.representedObject as? String, change.id.rawValue)
            XCTAssertLessThanOrEqual(item.title.count, ReviewPathText.lineLimit)
            XCTAssertTrue(item.isEnabled)
            XCTAssertEqual(item.toolTip?.contains(ReviewPathText.route(of: change)), true)
            XCTAssertEqual(item.accessibilityLabel(), item.toolTip)
        }
        let long = try XCTUnwrap(view.pathsPopUp.itemArray.first { $0.title.contains("…") }, "Long routes are cut")
        XCTAssertGreaterThan(long.toolTip?.count ?? 0, long.title.count)
        XCTAssertEqual(view.pathsPopUp.indexOfSelectedItem, 0)
        XCTAssertNil(view.state.highlightedPathID)
    }

    func testThePathsPopUpIsEmptyAndDisabledWithoutChangedPaths() throws {
        let (view, report) = try makeReview()
        XCTAssertFalse(view.pathsPopUp.isEnabled, "No path report")
        XCTAssertEqual(view.pathsPopUp.itemTitles, ["Paths"])

        view.setPathReport(FlowPathDeltaReport(
            base: RevisionIdentity("other"),
            target: report.target,
            functions: FlowPathDeltaReport(report: report).functions
        ))
        XCTAssertFalse(view.pathsPopUp.isEnabled, "Paths of another range")
        XCTAssertEqual(view.pathsPopUp.itemTitles, ["Paths"])

        view.setPathReport(FlowPathDeltaReport(report: report))
        XCTAssertTrue(view.pathsPopUp.isEnabled)
        let declaration = try XCTUnwrap(view.nonCallableTriageRows.first)
        view.selectTriageRow(declaration)
        XCTAssertFalse(view.pathsPopUp.isEnabled, "A declaration has no paths")
        XCTAssertEqual(view.pathsPopUp.itemTitles, ["Paths"])
        XCTAssertNotNil(view.pathsPopUp.toolTip)
    }

    func testSwitchingFunctionsReloadsTheMenuAndDropsTheHighlightWithoutAPreference() throws {
        let (view, report) = try makeReview()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        view.setPathReport(FlowPathDeltaReport(report: report))
        choosePath(at: 2, in: view)
        XCTAssertNotNil(view.state.highlightedPathID)
        let shippingTitles = view.pathsPopUp.itemTitles
        recorder.events = []

        let audit = try XCTUnwrap(row(named: "auditOrder", in: view))
        view.tableView.selectRowIndexes([audit], byExtendingSelection: false)

        XCTAssertTrue(view.displayedFunctionName.contains("auditOrder"))
        XCTAssertNotEqual(view.pathsPopUp.itemTitles, shippingTitles)
        XCTAssertEqual(view.pathsPopUp.itemTitles.dropFirst(2).first, "+ for items done → exit")
        XCTAssertEqual(view.pathsPopUp.indexOfSelectedItem, 0)
        XCTAssertNil(view.state.highlightedPathID)
        XCTAssertNil(view.overlays.highlightedPathID)
        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertNil(view.graphView.emphasizedEdgeStableIDs)
        XCTAssertEqual(recorder.preferences, [])
        XCTAssertEqual(recorder.events, [.state(view.state, .user)], "One user change, with no path")
    }

    func testRedrawingTheSameFunctionKeepsTheMenu() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        choosePath(at: 3, in: view)
        let items = view.pathsPopUp.itemArray
        let highlighted = view.state.highlightedPathID

        view.setCollapsesUnchanged(true)
        view.setPresentation(.beforeAfter)
        view.setPresentation(.delta)
        try view.selectGraphNode(withStableID: XCTUnwrap(view.sourceBackedNodeStableIDs.first))
        view.setNoise(.hideFormatting)

        XCTAssertEqual(view.pathsPopUp.itemArray.count, items.count)
        for (now, before) in zip(view.pathsPopUp.itemArray, items) {
            XCTAssertTrue(now === before, "The menu was not rebuilt")
        }
        XCTAssertEqual(view.state.highlightedPathID, highlighted)
        XCTAssertEqual(view.pathsPopUp.indexOfSelectedItem, 3)
    }

    // MARK: Emphasis

    func testChoosingAPathEmphasizesItsNodesAndEdgesAndReportsIt() throws {
        let (view, report) = try makeReview()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        view.setPathReport(FlowPathDeltaReport(report: report))
        let change = try displayedPaths(of: view, in: report)[1]
        recorder.events = []

        choosePath(at: 3, in: view)

        XCTAssertEqual(view.state.highlightedPathID, change.id.rawValue)
        XCTAssertEqual(view.pathsPopUp.indexOfSelectedItem, 3)
        let nodes = Set(change.steps.map(\.nodeID.rawValue))
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs, nodes)
        XCTAssertEqual(view.highlightedPathNodeIDs().map { Set($0.map(\.rawValue)) }, nodes)
        let edges = try XCTUnwrap(view.graphView.emphasizedEdgeStableIDs)
        let graph = try XCTUnwrap(view.currentProjection?.graph)
        let pathEdges = graph.edges.filter { edges.contains($0.id.rawValue) }
        let newPath = change.steps.filter { $0.presence != .old }.map(\.nodeID)
        for (source, target) in zip(newPath, newPath.dropFirst()) {
            XCTAssertTrue(
                pathEdges.contains { $0.source == source && $0.target == target },
                "\(source.rawValue) → \(target.rawValue)"
            )
        }
        for edge in pathEdges {
            XCTAssertNotEqual(edge.kind, .dataDependency)
            XCTAssertTrue(nodes.contains(edge.source.rawValue) && nodes.contains(edge.target.rawValue))
        }
        let opacities = view.graphView.edgeOpacities
        for edge in graph.edges {
            let expected: Float = edges.contains(edge.id.rawValue) ? 1 : FlowGraphView.dimmedOpacity
            XCTAssertEqual(opacities["edge:\(edge.id.rawValue)"], expected, edge.id.rawValue)
        }
        XCTAssertEqual(recorder.events, [.state(view.state, .user)])

        choosePath(at: 0, in: view)
        XCTAssertNil(view.state.highlightedPathID)
        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertNil(view.graphView.emphasizedEdgeStableIDs)
        XCTAssertTrue(view.graphView.edgeOpacities.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(recorder.preferences, [])
    }

    func testAPathThatEndsAtALoopHeaderEmphasizesItsBackEdge() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        let paths = try displayedPaths(of: view, in: report)
        let index = try XCTUnwrap(paths.firstIndex { $0.terminal.kind == .loopBack })

        choosePath(at: index + 2, in: view)

        let header = try XCTUnwrap(paths[index].terminal.headerID)
        let last = try XCTUnwrap(paths[index].steps.last?.nodeID)
        let edges = try XCTUnwrap(view.graphView.emphasizedEdgeStableIDs)
        let graph = try XCTUnwrap(view.currentProjection?.graph)
        XCTAssertTrue(graph.edges.contains {
            $0.source == last && $0.target == header && $0.kind == .loopBack && edges.contains($0.id.rawValue)
        })
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs?.contains(header.rawValue), true)
    }

    func testLegacyPathReportsRebuildTheSameHighlightFromTheDisplayedGraphs() throws {
        let (view, report) = try makeReview()
        let fresh = FlowPathDeltaReport(report: report)
        view.setPathReport(fresh)
        let delta = try XCTUnwrap(view.currentPathDelta)
        let loop = try XCTUnwrap(delta.paths.first { $0.terminal.kind == .loopBack })
        view.setHighlightedPath(loop.id.rawValue)
        let original = try XCTUnwrap(view.highlightedPathEdgeIDs())
        XCTAssertFalse(original.isEmpty)

        let legacy = FlowPathChange(
            id: loop.id,
            kind: loop.kind,
            signature: loop.signature,
            oldSignature: loop.oldSignature,
            steps: loop.steps,
            terminal: loop.terminal,
            oldTerminal: loop.oldTerminal
        )
        view.setPathReport(FlowPathDeltaReport(base: report.base, target: report.target, functions: [
            FlowPathDelta(
                id: delta.id,
                displayName: delta.displayName,
                path: delta.path,
                paths: [legacy],
                pathCounts: delta.pathCounts
            )
        ]))
        view.setHighlightedPath(loop.id.rawValue)
        XCTAssertEqual(view.highlightedPathEdgeIDs(), original)
    }

    func testAPathAndASliceClearEachOther() throws {
        let (view, report) = try makeReview()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        view.setPathReport(FlowPathDeltaReport(report: report))
        let node = try XCTUnwrap(view.sourceBackedNodeStableIDs.first)
        view.selectGraphNode(withStableID: node)
        choosePath(at: 2, in: view)

        view.setSlice(.forward)
        XCTAssertEqual(view.state.slice, .forward)
        XCTAssertNil(view.state.highlightedPathID)
        XCTAssertEqual(view.pathsPopUp.indexOfSelectedItem, 0)
        XCTAssertNil(view.graphView.emphasizedEdgeStableIDs)
        XCTAssertNotNil(view.emphasizedGraphNodeStableIDs, "The slice is drawn")

        recorder.events = []
        choosePath(at: 2, in: view)
        XCTAssertNil(view.state.slice)
        XCTAssertEqual(view.sliceButton.state, .off)
        XCTAssertNotNil(view.state.highlightedPathID)
        XCTAssertNotNil(view.graphView.emphasizedEdgeStableIDs)
        XCTAssertEqual(recorder.events.count, 1, "One user state change, and no preference")

        view.sliceButton.performClick(nil)
        XCTAssertNil(view.state.highlightedPathID, "Arming the slice from its control clears the path too")
        XCTAssertEqual(recorder.preferences, [.slice(.forward)])
    }

    func testAWalkthroughStepIsDrawnOverAPath() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        choosePath(at: 2, in: view)

        view.startWalkthrough()

        XCTAssertNotNil(view.activeWalkthroughSteps.first)
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs, view.currentWalkthroughEmphasis)
        XCTAssertNil(view.highlightedPathNodeIDs(), "A running walkthrough hides the path")
        XCTAssertNil(view.graphView.emphasizedEdgeStableIDs)
    }

    func testCollapsingUnchangedRegionsKeepsTheHighlightedPathOnScreen() throws {
        let (view, report) = try makeCheckoutReview()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        view.setPathReport(FlowPathDeltaReport(report: report))
        view.setCollapsesUnchanged(true)
        let folded = Set(view.currentGraphNodeStableIDs)
        XCTAssertFalse(view.overlays.regionCollapse.summaries.isEmpty, "Collapse Unchanged folds a region")
        let paths = try displayedPaths(of: view, in: report)
        var unfolded = false

        for index in paths.indices {
            recorder.events = []
            choosePath(at: index + 2, in: view)
            let nodes = try XCTUnwrap(view.highlightedPathNodeIDs()).map(\.rawValue)
            unfolded = unfolded || !Set(nodes).isSubset(of: folded)
            for node in nodes {
                XCTAssertTrue(view.graphView.containsNode(withStableID: node), "Path \(index) hides \(node)")
                XCTAssertFalse(view.isCollapsedSummary(node))
            }
            XCTAssertEqual(view.emphasizedGraphNodeStableIDs, Set(nodes), "Path \(index)")
            let edges = try XCTUnwrap(view.highlightedPathEdgeIDs()).map(\.rawValue)
            XCTAssertFalse(edges.isEmpty, "Path \(index)")
            XCTAssertEqual(view.graphView.emphasizedEdgeStableIDs, Set(edges), "Path \(index)")
            XCTAssertEqual(recorder.events, [.state(view.state, .user)], "Path \(index)")
        }
        XCTAssertTrue(unfolded, "A path runs through a region Collapse Unchanged folds")

        choosePath(at: 0, in: view)
        XCTAssertEqual(Set(view.currentGraphNodeStableIDs), folded, "Without a path the region folds again")
        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
    }

    func testAPathUnfoldsAgainWhenAWalkthroughEnds() throws {
        let (view, report) = try makeCheckoutReview()
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        view.setPathReport(FlowPathDeltaReport(report: report))
        view.setCollapsesUnchanged(true)
        try choosePath(at: unfoldingPathIndex(in: view, report: report) + 2, in: view)
        let nodes = try XCTUnwrap(view.highlightedPathNodeIDs()).map(\.rawValue)

        view.startWalkthrough()
        XCTAssertNotNil(view.walkthroughIndex)
        XCTAssertFalse(
            nodes.allSatisfy(view.graphView.containsNode(withStableID:)),
            "The walkthrough's drawing folds the path's regions"
        )

        recorder.events = []
        view.walkthroughDone(NSButton())
        XCTAssertNil(view.walkthroughIndex)
        try assertPathOnScreen(in: view)
        XCTAssertEqual(try XCTUnwrap(view.highlightedPathNodeIDs()).map(\.rawValue).sorted(), nodes.sorted())
        XCTAssertEqual(recorder.events, [.state(view.state, .user)])
    }

    func testASliceThatReplacesAPathFoldsItsRegionsAgain() throws {
        let (view, report) = try makeCheckoutReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        view.setCollapsesUnchanged(true)
        let folded = Set(view.currentGraphNodeStableIDs)
        let origin = try XCTUnwrap(view.sourceBackedNodeStableIDs
            .first { folded.contains($0) && !view.isCollapsedSummary($0) })
        view.selectGraphNode(withStableID: origin)
        try choosePath(at: unfoldingPathIndex(in: view, report: report) + 2, in: view)
        XCTAssertNotEqual(Set(view.currentGraphNodeStableIDs), folded)

        view.sliceButton.performClick(nil)

        XCTAssertNotNil(view.state.slice)
        XCTAssertNil(view.state.highlightedPathID)
        XCTAssertEqual(Set(view.currentGraphNodeStableIDs), folded, "The path's regions fold again")
        XCTAssertNil(view.graphView.emphasizedEdgeStableIDs)
    }

    func testFunctionsSharingAnIDListTheirOwnPaths() throws {
        let report = try makeOverloadReport()
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(report)
        view.setPathReport(FlowPathDeltaReport(report: report))
        let rows = overloadRows(in: view)
        XCTAssertEqual(rows.count, 2)
        let ids = rows.compactMap { view.rows[$0].entity?.function?.id }
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 1, "The overloads share a function-delta ID")
        var shown: [[String]] = []

        for row in rows {
            view.selectTriageRow(row)
            let function = try XCTUnwrap(view.currentFunction)
            let nodeIDs = Set(function.nodes.map(\.id))
            let delta = try XCTUnwrap(view.currentPathDelta)
            XCTAssertFalse(delta.paths.isEmpty, function.displayName)
            XCTAssertTrue(delta.paths.allSatisfy { $0.steps.allSatisfy { nodeIDs.contains($0.nodeID) } })
            let listed = view.pathsPopUp.itemArray.compactMap { $0.representedObject as? String }
            XCTAssertEqual(listed, delta.paths.map(\.id.rawValue))
            shown.append(listed)

            choosePath(at: 2, in: view)
            try assertPathOnScreen(in: view)
        }
        XCTAssertNotEqual(shown.first, shown.last, "Each overload lists its own paths")

        let legacy = FlowPathDeltaReport(report: report).functions.map { delta in
            FlowPathDelta(
                id: delta.id,
                displayName: delta.displayName,
                path: delta.path,
                paths: delta.paths,
                pathCounts: delta.pathCounts
            )
        }
        view.setPathReport(FlowPathDeltaReport(base: report.base, target: report.target, functions: legacy))
        for (row, expected) in zip(rows, shown) {
            view.selectTriageRow(row)
            XCTAssertEqual(view.pathsPopUp.itemArray.compactMap { $0.representedObject as? String }, expected)
        }
    }

    func testOnlyDeltaDrawsThePath() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        choosePath(at: 2, in: view)
        let highlighted = view.state.highlightedPathID

        view.setPresentation(.calls)
        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertNil(view.graphView.emphasizedEdgeStableIDs)
        XCTAssertEqual(view.state.highlightedPathID, highlighted, "The highlight waits for Delta")

        view.setPresentation(.delta)
        XCTAssertNotNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertNotNil(view.graphView.emphasizedEdgeStableIDs)
    }

    // MARK: State

    func testSavedPathStateRestoresThroughTheHostSetter() throws {
        let saved = try {
            let (view, report) = try makeReview()
            view.setPathReport(FlowPathDeltaReport(report: report))
            choosePath(at: 4, in: view)
            return try JSONEncoder().encode(view.state)
        }()
        let state = try JSONDecoder().decode(FlowReviewState.self, from: saved)
        XCTAssertNotNil(state.highlightedPathID)

        let (restored, report) = try makeReview()
        let recorder = ReviewStateRecorder()
        restored.delegate = recorder
        restored.setPathReport(FlowPathDeltaReport(report: report))
        restored.setHighlightedPath(state.highlightedPathID)

        XCTAssertEqual(restored.state, state)
        XCTAssertEqual(restored.pathsPopUp.indexOfSelectedItem, 4)
        XCTAssertNotNil(restored.graphView.emphasizedEdgeStableIDs)
        XCTAssertEqual(recorder.events, [.state(state, .host)])

        restored.setHighlightedPath("flow-path:unknown")
        XCTAssertNil(restored.state.highlightedPathID, "An ID the function does not list clears the highlight")
        restored.setHighlightedPath(state.highlightedPathID)
        restored.setHighlightedPath(nil)
        XCTAssertNil(restored.state.highlightedPathID)
        XCTAssertEqual(recorder.preferences, [])
    }

    func testDroppingThePathReportDropsTheHighlight() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report))
        choosePath(at: 2, in: view)

        view.setPathReport(nil)

        XCTAssertNil(view.state.highlightedPathID)
        XCTAssertFalse(view.pathsPopUp.isEnabled)
        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
    }

    // MARK: Graph view

    func testEdgeEmphasisDimsTheOtherEdgesAndHoldsAcrossDisplays() {
        let ids = ["entry", "work", "exit"].map(StableID.init(rawValue:))
        let graph = ControlFlowGraph(
            entityID: StableID(rawValue: "e"),
            nodes: zip(ids, [FlowNodeKind.entry, .basicBlock, .exit]).enumerated().map { order, pair in
                FlowNode(id: pair.0, kind: pair.1, label: pair.0.rawValue, sourceOrder: order)
            },
            edges: [
                FlowEdge(id: StableID(rawValue: "e1"), source: ids[0], target: ids[1], kind: .fallthrough),
                FlowEdge(id: StableID(rawValue: "e2"), source: ids[1], target: ids[2], kind: .fallthrough)
            ],
            entryID: ids[0],
            exitID: ids[2],
            errorExitID: StableID(rawValue: "error")
        )
        let view = FlowGraphView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        let layout = DominatorAnchoredLayout().layout(graph: graph)
        view.display(graph: graph, layout: layout)
        XCTAssertEqual(view.edgeOpacities, ["edge:e1": 1, "edge:e2": 1])

        view.emphasizeEdges(withStableIDs: ["e1"])
        XCTAssertEqual(view.emphasizedEdgeStableIDs, ["e1"])
        XCTAssertEqual(view.edgeOpacities, ["edge:e1": 1, "edge:e2": FlowGraphView.dimmedOpacity])

        view.display(graph: graph, layout: layout)
        XCTAssertEqual(view.edgeOpacities, ["edge:e1": 1, "edge:e2": FlowGraphView.dimmedOpacity])
        view.emphasizeNodes(withStableIDs: ["work"])
        XCTAssertEqual(view.edgeOpacities["edge:e2"], FlowGraphView.dimmedOpacity, "Nodes and edges are separate")

        view.emphasizeEdges(withStableIDs: nil)
        XCTAssertNil(view.emphasizedEdgeStableIDs)
        XCTAssertEqual(view.edgeOpacities, ["edge:e1": 1, "edge:e2": 1])
    }

    // MARK: Helpers

    private func makeReview() throws -> (FlowDeltaReviewView, RevisionFlowDeltaReport) {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)
        return (view, report)
    }

    /// A review of `checkout`, whose unchanged loop Collapse Unchanged folds while the call after it changed.
    private func makeCheckoutReview() throws -> (FlowDeltaReviewView, RevisionFlowDeltaReport) {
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
        """
        let new = old.replacingOccurrences(of: "log(total)", with: "audit(total)")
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
        XCTAssertTrue(view.displayedFunctionName.hasPrefix("checkout"))
        return (view, report)
    }

    /// The index of the first displayed path that runs through a region Collapse Unchanged folds.
    private func unfoldingPathIndex(in view: FlowDeltaReviewView, report: RevisionFlowDeltaReport) throws -> Int {
        let folded = Set(view.currentGraphNodeStableIDs)
        return try XCTUnwrap(displayedPaths(of: view, in: report).firstIndex { change in
            !Set(change.steps.map(\.nodeID.rawValue)).isSubset(of: folded)
        })
    }

    /// Asserts that every node of the highlighted path is on screen and emphasized, with its edges.
    private func assertPathOnScreen(
        in view: FlowDeltaReviewView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let nodes = try XCTUnwrap(view.highlightedPathNodeIDs(), file: file, line: line).map(\.rawValue)
        for node in nodes {
            XCTAssertTrue(view.graphView.containsNode(withStableID: node), node, file: file, line: line)
        }
        XCTAssertEqual(view.emphasizedGraphNodeStableIDs, Set(nodes), file: file, line: line)
        let edges = try XCTUnwrap(view.highlightedPathEdgeIDs(), file: file, line: line).map(\.rawValue)
        XCTAssertFalse(edges.isEmpty, file: file, line: line)
        XCTAssertEqual(view.graphView.emphasizedEdgeStableIDs, Set(edges), file: file, line: line)
    }

    private func displayedPaths(of view: FlowDeltaReviewView, in report: RevisionFlowDeltaReport) throws
        -> [FlowPathChange]
    {
        let function = try XCTUnwrap(view.currentFunction)
        return try XCTUnwrap(FlowPathDeltaReport(report: report).functions.first { $0.id == function.id }).paths
    }

    /// Chooses the Paths pop-up's item at `index` as a click would, through the pop-up's action.
    private func choosePath(at index: Int, in view: FlowDeltaReviewView) {
        view.pathsPopUp.selectItem(at: index)
        view.pathsPopUp.sendAction(view.pathsPopUp.action, to: view.pathsPopUp.target)
    }

    private func row(named name: String, in view: FlowDeltaReviewView) -> Int? {
        (0 ..< view.triageRowCount).first { row in
            view.rows[row].entity?.function?.displayName.hasPrefix(name) == true
        }
    }
}

extension ReviewPathOverlayTests {
    func testTruncatedPathMenuReportsHowManyChangesWereListed() throws {
        let (view, report) = try makeReview()
        view.setPathReport(FlowPathDeltaReport(report: report, options: FlowPathOptions(maximumPathChanges: 1)))
        let delta = try XCTUnwrap(view.currentPathDelta)
        let countItem = try XCTUnwrap(view.pathsPopUp.itemArray.last)

        XCTAssertTrue(delta.truncated)
        XCTAssertEqual(delta.paths.count, 1)
        XCTAssertGreaterThan(delta.changeCounts.total, 1)
        XCTAssertEqual(countItem.title, "1 of \(delta.changeCounts.total) changed paths shown")
        XCTAssertFalse(countItem.isEnabled)
        XCTAssertNil(countItem.representedObject)
        choosePath(at: 2, in: view)
        XCTAssertEqual(view.state.highlightedPathID, delta.paths[0].id.rawValue)
    }

    func testAPathFromALegacyReportDoesNotGuessEdgesWithoutGraphs() throws {
        let (view, report) = try makeReview()
        let original = try XCTUnwrap(view.currentFunction)
        let file = try XCTUnwrap(view.currentFile)
        let path = try XCTUnwrap(FlowPathDelta(function: original).paths.first)
        let summary = FunctionFlowDelta(
            id: original.id,
            entityChange: original.entityChange,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: original.nodes,
            edges: original.edges
        )
        view.display(RevisionFlowDeltaReport(base: report.base, target: report.target, files: [
            FileFlowDelta(comparison: file.comparison, entityChanges: [summary.entityChange], functionDeltas: [summary])
        ]))
        let legacy = FlowPathChange(
            id: path.id,
            kind: path.kind,
            signature: path.signature,
            oldSignature: path.oldSignature,
            steps: path.steps,
            terminal: path.terminal,
            oldTerminal: path.oldTerminal
        )
        view.setPathReport(FlowPathDeltaReport(base: report.base, target: report.target, functions: [
            FlowPathDelta(
                id: summary.id,
                displayName: summary.displayName,
                path: summary.path,
                paths: [legacy],
                pathCounts: FlowPathCounts(old: nil, new: nil)
            )
        ]))
        view.setHighlightedPath(path.id.rawValue)

        XCTAssertEqual(view.state.highlightedPathID, path.id.rawValue)
        XCTAssertFalse(try XCTUnwrap(view.highlightedPathNodeIDs()).isEmpty)
        XCTAssertNil(view.highlightedPathEdgeIDs())
    }
}
