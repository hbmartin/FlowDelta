import AppKit
import FlowDeltaCore
import FlowDeltaLayout
import Foundation
import OSLog

/// Shows the selected triage row in the current review mode and keeps the slice, graphs and source in step.
extension FlowDeltaReviewView {
    func show(row: ReviewRow) {
        let sameFunction = row.function.map {
            currentFunction?.id == $0.id && currentFunction?.entityChange.entityID == $0.entityChange.entityID
        } ?? false
        let selection = sameFunction && presentation == .delta ? graphView.selectedStableID : nil
        if !sameFunction, case .current? = sliceArm?.selection {
            sliceArm = nil
        }
        currentFile = row.file
        currentFunction = row.function.map { FlowNoiseFilter.apply(noisePolicy, to: $0).function }
        guard let function = currentFunction else {
            showFunctionTitle((row.change.new ?? row.change.old)?.qualifiedName ?? "Entity")
            displayPlaceholder("No callable flow graph")
            currentProjection = nil
            callNodesByID = [:]
            sourceView.display(row.file.comparison.new ?? row.file.comparison.old, title: "Source")
            updateSliceFocus()
            return
        }
        let classifications = function.classifications.map(\.reviewLabel).joined(separator: ", ")
        showFunctionTitle(function.displayName
            + (classifications.isEmpty ? "" : " — \(classifications)"))
        renderCurrentMode(
            animated: currentProjection != nil && !reducesMotion,
            restoring: selection
        )
        if !sameFunction, presentation == .delta, let projection = currentProjection {
            // Open on the graph's leading edge, with its loop lanes, when that still shows where the review starts.
            let firstChange = graphView.nodeReadingOrder.first { id in
                [.added, .removed, .modified].contains(projection.states[id])
            }
            graphView.revealStart(
                entry: projection.graph.entryID,
                keeping: graphView.selectedStableID.map(StableID.init(rawValue:)) ?? firstChange
            )
        }
    }

    /// Titles the detail pane. The title is cut to the room the legend leaves, so its tooltip holds all of it, as its
    /// accessibility value does.
    func showFunctionTitle(_ title: String) {
        functionLabel.stringValue = title
        functionLabel.toolTip = title.isEmpty ? nil : title
    }

    @objc func reviewModeChanged(_ sender: NSSegmentedControl) {
        withoutReportingChanges { renderCurrentMode(animated: false) }
        reportUserPreference(.presentation(presentation))
    }

    @objc func toggleSlice(_ sender: NSButton) {
        guard sliceControlsAvailable else {
            updateSliceFocus()
            return
        }
        applySlice(sender.state == .on ? preferredSliceDirection : nil)
        reportUserPreference(.slice(armedSliceDirection))
    }

    @objc func sliceDirectionChanged(_ sender: NSSegmentedControl) {
        guard sliceControlsAvailable, armedSliceDirection != nil else {
            updateSliceFocus()
            return
        }
        applySlice(preferredSliceDirection)
        reportUserPreference(.slice(armedSliceDirection))
    }

    /// The node a slice is drawn from: the selected node of the delta graph while Slice is on, otherwise nil.
    var sliceOrigin: StableID? {
        guard sliceControlsAvailable, armedSliceDirection != nil,
              currentProjection != nil,
              let selectedID = graphView.selectedStableID,
              graphView.containsNode(withStableID: selectedID)
        else { return nil }
        return StableID(rawValue: selectedID)
    }

    func updateSliceFocus() {
        syncPathOverlay()
        sliceButton.isEnabled = sliceControlsAvailable
        sliceDirectionControl.isEnabled = sliceControlsAvailable
        sliceButton.state = sliceControlsAvailable && armedSliceDirection != nil ? .on : .off
        sliceButton.toolTip = walkthroughIndex == nil ? nil : "Slice is paused during the walkthrough."
        if let armedSliceDirection {
            sliceDirectionControl.selectedSegment = armedSliceDirection.segmentIndex
        }
        guard let id = sliceOrigin, let currentProjection, let armedSliceDirection else {
            graphView.emphasizeNodes(
                withStableIDs: currentWalkthroughEmphasis ?? highlightedPathNodeIDs().map { Set($0.map(\.rawValue)) }
            )
            comparisonGraphView.emphasizeNodes(withStableIDs: nil)
            return
        }
        let slice = armedSliceDirection == .backward
            ? currentProjection.backwardSlice(from: id)
            : currentProjection.forwardSlice(from: id)
        graphView.emphasizeNodes(withStableIDs: Set(slice.map(\.rawValue)))
    }

    func renderCurrentMode(animated: Bool, restoring selection: String? = nil) {
        if presentation != .delta {
            endWalkthroughSilently()
        }
        // The node the popover points at may leave the graph.
        closeExplanation(returningFocus: false)
        guard let function = currentFunction else {
            updateSliceFocus()
            return
        }
        let transferFocus = presentation != .beforeAfter && window?.firstResponder === comparisonGraphView
        let previousSummaries = overlays.regionCollapse.summaries
        callNodesByID = [:]
        graphView.emphasizeNodes(withStableIDs: nil)
        comparisonGraphView.emphasizeNodes(withStableIDs: nil)
        switch presentation {
        case .beforeAfter:
            renderJuxtaposed(function)
        case .calls:
            renderCallGraph(for: function)
        case .delta:
            renderDelta(function, animated: animated)
        }
        restoreCurrentFunctionSource()
        if !restorePausedSlice(),
           let restoredID = selection.flatMap({ drawnNodeID(standingFor: $0, after: previousSummaries) })
        {
            restoreGraphSelection(restoredID)
        }
        updateSliceFocus()
        if transferFocus {
            window?.makeFirstResponder(graphView)
        }
    }

    @discardableResult
    func restorePausedSlice() -> Bool {
        guard sliceControlsAvailable, armedSliceDirection != nil,
              case let .paused(selection)? = sliceArm?.selection
        else { return false }
        sliceArm?.selection = .current
        guard let selection, graphView.containsNode(withStableID: selection) else { return false }
        restoreGraphSelection(selection)
        return true
    }

    private func restoreGraphSelection(_ selection: String) {
        withoutReportingChanges {
            graphView.selectNode(withStableID: selection)
            flowGraphView(graphView, didSelectNodeWithStableID: selection)
        }
    }

    /// Shows the source the displayed function lives in: the base, selecting the function, when it was removed, and
    /// otherwise the target, or the base when the file is gone.
    func restoreCurrentFunctionSource() {
        guard let currentFile else { return }
        if let change = currentFunction?.entityChange, change.new == nil, let removed = change.old,
           let base = currentFile.comparison.old
        {
            sourceView.display(base, title: "Base source")
            sourceView.highlight(removed.range)
            return
        }
        let snapshot = currentFile.comparison.new ?? currentFile.comparison.old
        let title = currentFile.comparison.new == nil ? "Base source" : "Target source"
        sourceView.display(snapshot, title: title)
    }

    func renderDelta(_ function: FunctionFlowDelta, animated: Bool) {
        setComparisonGraphVisible(false)
        let projection = displayedProjection(for: function)
        let anchors = currentLayout.map { layout in
            Dictionary(uniqueKeysWithValues: layout.nodeFrames.map { (
                $0.key,
                CGPoint(x: $0.value.midX, y: $0.value.midY)
            ) })
        } ?? [:]
        let layout = layoutEngine.layout(
            graph: projection.graph,
            nodeSizes: deltaNodeSizes(for: projection.graph),
            anchors: anchors
        )
        graphView.selectNode(withStableID: nil)
        graphView.display(
            graph: projection.graph,
            layout: layout,
            decorations: decorations(for: projection),
            edgeStates: projection.edgeStates,
            animated: animated
        )
        currentProjection = projection
        decorateCollapsedSummaries()
        decorateExplainActions(in: graphView)
        groupDeltaRegions(of: function, projection: projection)
        currentLayout = layout
        Self.logger.debug(
            "Rendered \(function.displayName, privacy: .public) delta with \(projection.graph.nodes.count) projected nodes"
        )
    }

    func renderJuxtaposed(_ function: FunctionFlowDelta) {
        setComparisonGraphVisible(true)
        currentProjection = FunctionDeltaProjection(function)
        let oldDecorations = Dictionary(uniqueKeysWithValues: function.nodes.compactMap { delta in
            delta.old.map { ($0.id, FlowNodeDecoration(state: delta.state, confidence: delta.confidence)) }
        })
        let newDecorations = Dictionary(uniqueKeysWithValues: function.nodes.compactMap { delta in
            delta.new.map { ($0.id, FlowNodeDecoration(state: delta.state, confidence: delta.confidence)) }
        })
        if let old = function.oldGraph?.withoutUnreachedErrorExit {
            display(old, in: graphView, decorations: oldDecorations)
            groupRegions(of: old, in: graphView, states: oldDecorations.compactMapValues(\.state))
            decorateExplainActions(in: graphView)
        } else {
            displayPlaceholder("Added function", in: graphView)
        }
        if let new = function.newGraph?.withoutUnreachedErrorExit {
            display(new, in: comparisonGraphView, decorations: newDecorations)
            groupRegions(of: new, in: comparisonGraphView, states: newDecorations.compactMapValues(\.state))
            decorateExplainActions(in: comparisonGraphView)
        } else {
            displayPlaceholder("Removed function", in: comparisonGraphView)
        }
        currentLayout = nil
        Self.logger.debug("Rendered juxtaposed graphs for \(function.displayName, privacy: .public)")
    }

    func renderCallGraph(for function: FunctionFlowDelta) {
        setComparisonGraphVisible(false)
        currentProjection = FunctionDeltaProjection(function)
        guard let callGraph = currentReport?.callGraph else {
            displayPlaceholder("No call graph available")
            return
        }
        let node = callNodeIdentities?.node(for: function.entityChange)
        // A path is its bytes, so a node of the same name in the file at the other spelling of the path, with an
        // accent composed the other way, is not the function's.
        let roots = node.map { Set([$0]) } ?? Set(callGraph.nodes.compactMap { candidate in
            let inFile = candidate.path.map { ExactPath.isSame($0, as: function.path) } == true
            return inFile && candidate.name == function.displayName ? candidate.id : nil
        })
        let neighborhood = callGraph.neighborhood(around: roots, radius: 1)
        let projection = project(neighborhood)
        callNodesByID = Dictionary(uniqueKeysWithValues: neighborhood.nodes.map { ($0.id, $0) })
        display(projection.graph, in: graphView, states: projection.states, edgeStates: projection.edgeStates)
        currentLayout = nil
        Self.logger.debug(
            "Rendered call neighborhood for \(function.displayName, privacy: .public): \(neighborhood.nodes.count) nodes"
        )
    }

    func project(_ callGraph: CallGraph) -> (
        graph: ControlFlowGraph,
        states: [StableID: DeltaState],
        edgeStates: [StableID: DeltaState]
    ) {
        guard !callGraph.nodes.isEmpty else {
            let graph = placeholderGraph("No calls in the selected neighborhood")
            return (graph, [:], [:])
        }
        let nodes = callGraph.nodes.enumerated().map { index, node in
            FlowNode(
                id: node.id,
                kind: .basicBlock,
                label: node.external ? "External • \(node.name)" : node.name,
                sourceRanges: node.range.map { [$0] } ?? [],
                sourceOrder: index
            )
        }
        let edges = callGraph.edges.map { edge in
            FlowEdge(id: edge.id, source: edge.caller, target: edge.callee, kind: .fallthrough, label: "calls")
        }
        let first = nodes[0].id
        return (
            ControlFlowGraph(
                entityID: StableID(namespace: "call-neighborhood", components: nodes.map(\.id.rawValue)),
                nodes: nodes,
                edges: edges,
                entryID: first,
                exitID: first,
                errorExitID: first
            ),
            Dictionary(uniqueKeysWithValues: callGraph.nodes.map { ($0.id, $0.state) }),
            Dictionary(uniqueKeysWithValues: callGraph.edges.map { ($0.id, $0.state) })
        )
    }

    func display(
        _ graph: ControlFlowGraph,
        in view: FlowGraphView,
        states: [StableID: DeltaState] = [:],
        edgeStates: [StableID: DeltaState] = [:]
    ) {
        display(
            graph,
            in: view,
            decorations: states.mapValues { FlowNodeDecoration(state: $0) },
            edgeStates: edgeStates
        )
    }

    /// Lays `graph` out with its nodes sized to their labels and shows it in `view`.
    func display(
        _ graph: ControlFlowGraph,
        in view: FlowGraphView,
        decorations: [StableID: FlowNodeDecoration],
        edgeStates: [StableID: DeltaState] = [:]
    ) {
        view.selectNode(withStableID: nil)
        view.display(
            graph: graph,
            layout: layoutEngine.layout(graph: graph, nodeSizes: FlowNodeMetrics.shared.sizes(for: graph)),
            decorations: decorations,
            edgeStates: edgeStates
        )
    }

    func displayPlaceholder(_ message: String) {
        setComparisonGraphVisible(false)
        displayPlaceholder(message, in: graphView)
        currentLayout = nil
    }

    func displayPlaceholder(_ message: String, in view: FlowGraphView) {
        display(placeholderGraph(message), in: view)
    }

    func placeholderGraph(_ message: String) -> ControlFlowGraph {
        let id = StableID(namespace: "review-placeholder", components: [message])
        let node = FlowNode(id: id, kind: .basicBlock, label: message, sourceOrder: 0)
        return ControlFlowGraph(
            entityID: id,
            nodes: [node],
            edges: [],
            entryID: id,
            exitID: id,
            errorExitID: id
        )
    }

    func setComparisonGraphVisible(_ visible: Bool) {
        if visible, comparisonGraphScrollView.superview == nil {
            graphHostSplit.addArrangedSubview(comparisonGraphScrollView)
            configureKeyViewLoop()
        } else if !visible, comparisonGraphScrollView.superview === graphHostSplit {
            comparisonGraphScrollView.removeFromSuperview()
            comparisonGraphView.selectNode(withStableID: nil)
            configureKeyViewLoop()
        }
    }

    /// Empties the graph, source and selection when the report has no entity to show.
    func clearDetail() {
        tableView.deselectAll(nil)
        currentFile = nil
        currentFunction = nil
        currentProjection = nil
        callNodesByID = [:]
        showFunctionTitle("")
        sliceArm = nil
        displayPlaceholder("No changes in this revision")
        sourceView.display(nil, title: "Source")
        updateSliceFocus()
        Self.logger.notice("Cleared the review detail because the revision has no entities")
    }

    /// Shows the file a call node lies in, or no source when the report has none at its path, so that the pane never
    /// keeps another file's source.
    ///
    /// A node carries the path and range of its function's target side, or of its base side when the function was
    /// removed. So a removed node shows the base snapshot at its path and any other node the target snapshot at its
    /// path, by their bytes: a file renamed only from one spelling of a path to the other, with an accent composed
    /// the other way, has the node's path on one side alone.
    func showSource(for callNode: CallGraphNode) {
        let usesBase = callNode.state == .removed
        let comparisons = currentReport?.files.lazy.map(\.comparison)
        // A node at a path of the other side alone, as a host's call graph may draw it, still shows that file.
        for onBase in [usesBase, !usesBase] {
            let snapshot = comparisons?.compactMap { onBase ? $0.old : $0.new }.first { snapshot in
                callNode.path.map { ExactPath.isSame(snapshot.path, as: $0) } == true
            }
            guard let snapshot else { continue }
            sourceView.display(snapshot, title: onBase ? "Base call source" : "Call source")
            sourceView.highlight(callNode.range)
            return
        }
        sourceView.display(nil, title: usesBase ? "Base call source" : "Call source")
    }
}
