import AppKit
import FlowDeltaCore
import FlowDeltaLayout
import OSLog

/// Which collapsed regions the reviewer opened, and the summaries the Delta graph draws.
struct ReviewRegionCollapseState: Hashable {
    /// Regions the reviewer expanded. They stay open until Collapse Unchanged is turned off or another function is
    /// shown.
    var expandedRegionIDs: Set<StableID> = []
    /// The summaries of the Delta graph last drawn, by summary node ID.
    var summaries: [StableID: FlowCollapsedRegion] = [:]
    /// While a render expands a region: the node it selects afterwards, which no region may hide.
    var revealing: StableID?
    /// While a render collapses a region again: that region, whose summary it selects afterwards.
    var keeping: StableID?
}

/// Region collapse: while Collapse Unchanged is on, the Delta graph folds each maximal unchanged region into a summary
/// node. Return, a double-click, the node menu or the summary's accessibility action expands it again; it stays open
/// for that function until Collapse Unchanged is turned off or another function is shown. The selection, the
/// walkthrough step's nodes, the origin of a paused slice and the highlighted path never collapse, and a selected
/// summary is never folded into the region around it.
extension FlowDeltaReviewView {
    /// The projection with fully retained regions replaced by summary nodes while Collapse Unchanged is on.
    func collapsingRegions(in projection: FunctionDeltaProjection) -> FunctionDeltaProjection {
        guard let collapse = regionCollapse(for: projection) else {
            overlays.regionCollapse.summaries = [:]
            return projection
        }
        overlays.regionCollapse.summaries = Dictionary(
            uniqueKeysWithValues: collapse.collapsedRegions.map { ($0.id, $0) }
        )
        let count = collapse.collapsedRegions.count
        Self.logger.debug("Collapsed \(count) unchanged regions of the delta graph")
        return count == 0 ? projection : FunctionDeltaProjection(collapse.function)
    }

    /// Gives each summary node its node count and construct.
    func applyRegionSummaries(
        to decorations: inout [StableID: FlowNodeDecoration],
        projection: FunctionDeltaProjection
    ) {
        for (id, summary) in overlays.regionCollapse.summaries where projection.states[id] != nil {
            var decoration = decorations[id] ?? summary.decoration
            decoration.summaryCount = summary.nodeCount
            decoration.summaryConstruct = summary.construct
            decorations[id] = decoration
        }
    }

    /// Gives each summary node drawn an accessibility action that expands it. Call it after the graph is displayed.
    /// The measured size of each node Delta draws. A summary is taller, to hold its count under its label.
    func deltaNodeSizes(for graph: ControlFlowGraph) -> [StableID: CGSize] {
        var sizes = FlowNodeMetrics.shared.sizes(for: graph)
        for id in overlays.regionCollapse.summaries.keys {
            sizes[id]?.height += FlowNodeView.summaryCaptionRoom
        }
        return sizes
    }

    func decorateCollapsedSummaries() {
        for summary in overlays.regionCollapse.summaries.values {
            guard let nodeView = graphView.nodeView(withStableID: summary.id.rawValue) else { continue }
            let id = summary.id.rawValue
            nodeView.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Expand \(summary.construct)") { [weak self] in
                    self?.expandSummary(withStableID: id) ?? false
                }
            ])
        }
    }

    /// Whether a node of the Delta graph is a summary standing for a collapsed region.
    func isCollapsedSummary(_ stableID: String) -> Bool {
        presentation == .delta && overlays.regionCollapse.summaries[StableID(rawValue: stableID)] != nil
            && graphView.containsNode(withStableID: stableID)
    }

    /// Expands the summary node, animating its nodes out of it unless motion is reduced, and selects the region's
    /// entry. Returns false when the node is not a summary on screen.
    @discardableResult
    func expandSummary(withStableID stableID: String) -> Bool {
        guard isCollapsedSummary(stableID),
              let summary = overlays.regionCollapse.summaries[StableID(rawValue: stableID)]
        else { return false }
        Self.logger.info("Expanding the collapsed \(summary.construct, privacy: .public)")
        expand(summary, revealing: summary.entryID)
        reportStateChange(.user)
        return true
    }

    /// Collapses again the innermost region the reviewer expanded around a node, with the regions expanded inside it,
    /// and selects its summary. Returns false when no expanded region around the node would collapse.
    @discardableResult
    func collapseExpandedRegion(containing stableID: String) -> Bool {
        guard let function = currentFunction, let region = expandedRegion(containing: stableID) else { return false }
        Self.logger.info("Collapsing an expanded \(region.kind.rawValue, privacy: .public) region again")
        let regions = FlowGraphCollapse.regions(of: function)
        overlays.regionCollapse.expandedRegionIDs.subtract(expandedRegionIDs(closingWith: region, among: regions))
        overlays.regionCollapse.keeping = region.id
        defer { overlays.regionCollapse.keeping = nil }
        withoutReportingChanges {
            // The selection would keep the region open.
            graphView.selectNode(withStableID: nil)
            renderCurrentMode(
                animated: !reducesMotion,
                restoring: FlowGraphCollapse.summaryID(forRegion: region.id).rawValue
            )
        }
        reportStateChange(.user)
        return true
    }

    /// The innermost region the reviewer expanded that holds the node and would collapse again.
    func expandedRegion(containing stableID: String) -> FlowRegion? {
        let id = StableID(rawValue: stableID)
        let expanded = overlays.regionCollapse.expandedRegionIDs
        guard presentation == .delta, overlays.collapsesUnchanged, !expanded.isEmpty, let function = currentFunction,
              graphView.containsNode(withStableID: stableID), !isCollapsedSummary(stableID)
        else { return nil }
        let regions = FlowGraphCollapse.regions(of: function)
        let anchors = renderAnchors(in: currentProjection?.graph, includingSelection: false)
        return regions
            .filter { expanded.contains($0.id) && $0.nodeIDs.contains(id) }
            .sorted { ($0.nodeIDs.count, $0.id) < ($1.nodeIDs.count, $1.id) }
            .first { region in
                FlowGraphCollapse(
                    function,
                    protecting: anchors.nodes,
                    keeping: anchors.regions.union([region.id]),
                    expandedRegionIDs: expanded.subtracting(expandedRegionIDs(closingWith: region, among: regions)),
                    regions: regions
                ).collapsedRegionIDs.contains(region.id)
            }
    }

    /// The Delta node a delta, base or target node ID is drawn as, expanding the collapsed region that hides it. Nil
    /// when Delta does not draw the node.
    func revealDeltaNode(forStableID stableID: String) -> String? {
        guard presentation == .delta, let function = currentFunction else { return nil }
        let projection = FunctionDeltaProjection(function)
        let given = StableID(rawValue: stableID)
        guard let id = projection.nodeDeltas[given] == nil ? projection.deltaID(forSourceID: given) : given
        else { return nil }
        if !graphView.containsNode(withStableID: id.rawValue),
           let summary = overlays.regionCollapse.summaries.values.first(where: { $0.nodeIDs.contains(id) }),
           isCollapsedSummary(summary.id.rawValue)
        {
            Self.logger.info("Expanding the collapsed \(summary.construct, privacy: .public) to show a node in it")
            expand(summary, revealing: id)
        }
        return graphView.containsNode(withStableID: id.rawValue) ? id.rawValue : nil
    }

    /// The node to select in place of `stableID` after a render: itself while it is drawn; on Delta, the entry of the
    /// summary it was once that summary is gone, or the summary that now hides that node.
    func drawnNodeID(
        standingFor stableID: String,
        after previousSummaries: [StableID: FlowCollapsedRegion]
    ) -> String? {
        if graphView.containsNode(withStableID: stableID) {
            return stableID
        }
        guard presentation == .delta else { return nil }
        let id = previousSummaries[StableID(rawValue: stableID)]?.entryID ?? StableID(rawValue: stableID)
        if graphView.containsNode(withStableID: id.rawValue) {
            return id.rawValue
        }
        return overlays.regionCollapse.summaries.values.first { $0.nodeIDs.contains(id) }?.id.rawValue
    }

    /// The Delta selection as the review state names it. A selected summary is named by its region's entry, which
    /// `selectGraphNode(withStableID:)` restores by expanding the region; the summary's own ID would not restore once
    /// the region is drawn another way.
    var reportedGraphSelection: String? {
        guard let selected = graphView.selectedStableID else { return nil }
        guard isCollapsedSummary(selected),
              let summary = overlays.regionCollapse.summaries[StableID(rawValue: selected)]
        else { return selected }
        return summary.entryID.rawValue
    }

    /// Forgets the regions the reviewer expanded once another function replaces `previous`, whichever presentation
    /// shows it.
    func forgetExpandedRegions(ifLeaving previous: FunctionFlowDelta?) {
        guard previous?.id != currentFunction?.id
            || previous?.entityChange.entityID != currentFunction?.entityChange.entityID
        else { return }
        overlays.regionCollapse.expandedRegionIDs = []
    }

    /// Lets a double-click on a summary node expand it. Single clicks still reach the nodes and select them.
    func configureSummaryExpansion() {
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(graphDoubleClicked(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.buttonMask = 0x1
        doubleClick.delaysPrimaryMouseButtonEvents = false
        graphView.addGestureRecognizer(doubleClick)
    }

    @objc func graphDoubleClicked(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended, let id = summaryStableID(at: recognizer.location(in: graphView)) else {
            return
        }
        expandSummary(withStableID: id)
    }

    /// The summary node under a point of the graph view, if any.
    func summaryStableID(at point: CGPoint) -> String? {
        overlays.regionCollapse.summaries.keys.sorted().map(\.rawValue).first { id in
            graphView.nodeView(withStableID: id)?.frame.contains(point) == true
        }
    }

    /// Draws the graph as it will look expanded, with the summary's nodes still inside its frame and the collapsed
    /// graph's edges, so the next animated display moves the nodes out of it and fades one set of edges into the other.
    func stageExpansion(of summary: FlowCollapsedRegion) {
        guard let function = currentFunction, let collapsed = currentProjection, let collapsedLayout = currentLayout,
              let summaryFrame = collapsedLayout.nodeFrames[summary.id]
        else { return }
        let next = displayedProjection(for: function)
        var frames: [StableID: CGRect] = [:]
        for node in next.graph.nodes {
            frames[node.id] = collapsedLayout.nodeFrames[node.id] ?? summaryFrame
        }
        frames[summary.id] = summaryFrame
        let summaryNode = FlowNode(id: summary.id, kind: .basicBlock, label: summary.label, sourceOrder: 0)
        let staged = ControlFlowGraph(
            entityID: next.graph.entityID,
            nodes: next.graph.nodes + [summaryNode],
            edges: collapsed.graph.edges,
            entryID: next.graph.entryID,
            exitID: next.graph.exitID,
            errorExitID: next.graph.errorExitID
        )
        var stagedDecorations = decorations(for: next)
        stagedDecorations[summary.id] = summary.decoration
        let stagedLayout = GraphLayoutResult(
            nodeFrames: frames,
            edgeRoutes: collapsedLayout.edgeRoutes,
            contentSize: collapsedLayout.contentSize,
            ranks: [:]
        )
        graphView.display(
            graph: staged,
            layout: stagedLayout,
            decorations: stagedDecorations,
            edgeStates: collapsed.edgeStates
        )
    }

    // MARK: Private

    /// Expands a summary's region and selects `nodeID`, which no region may hide meanwhile. The region's nodes move
    /// out of the summary unless motion is reduced.
    private func expand(_ summary: FlowCollapsedRegion, revealing nodeID: StableID) {
        overlays.regionCollapse.expandedRegionIDs.insert(summary.regionID)
        overlays.regionCollapse.revealing = nodeID
        defer { overlays.regionCollapse.revealing = nil }
        let animates = !reducesMotion
        if animates {
            stageExpansion(of: summary)
        }
        withoutReportingChanges {
            renderCurrentMode(animated: animates, restoring: nodeID.rawValue)
        }
    }

    /// The collapse of the displayed function, or nil when Collapse Unchanged is off, which forgets expanded regions.
    private func regionCollapse(for projection: FunctionDeltaProjection) -> FlowGraphCollapse? {
        guard overlays.collapsesUnchanged, let function = currentFunction, function.id == projection.graph.entityID
        else {
            overlays.regionCollapse.expandedRegionIDs = []
            return nil
        }
        let anchors = renderAnchors(in: projection.graph, includingSelection: true)
        return FlowGraphCollapse(
            function,
            protecting: anchors.nodes,
            keeping: anchors.regions,
            expandedRegionIDs: overlays.regionCollapse.expandedRegionIDs
        )
    }

    /// What a render must leave drawn. Nodes no region may hide: the highlighted path, the walkthrough step's nodes
    /// and the ends of its edges in `graph`, the node a render reveals, and the selection (when asked) and the origin
    /// of a paused slice when they are nodes. Regions whose summaries stay drawn: the selection's and the paused
    /// slice's when they are summaries, and the region a render collapses again.
    private func renderAnchors(
        in graph: ControlFlowGraph?,
        includingSelection: Bool
    ) -> (nodes: Set<StableID>, regions: Set<StableID>) {
        var nodes = highlightedPathNodeIDs() ?? []
        nodes.formUnion([overlays.regionCollapse.revealing].compactMap(\.self))
        var regions = Set([overlays.regionCollapse.keeping].compactMap(\.self))
        if let walkthroughIndex, walkthroughSteps.indices.contains(walkthroughIndex) {
            let step = walkthroughSteps[walkthroughIndex]
            nodes.formUnion(step.nodeIDs + step.affectedNodeIDs)
            let edgeIDs = Set(step.edgeIDs ?? [])
            for edge in graph?.edges ?? [] where edgeIDs.contains(edge.id) {
                nodes.formUnion([edge.source, edge.target])
            }
        }
        var anchoredIDs = includingSelection ? [graphView.selectedStableID].compactMap(\.self) : []
        if let arm = sliceArm, arm.belongs(to: currentFunction), case let .paused(origin?) = arm.selection {
            anchoredIDs.append(origin)
        }
        for anchored in anchoredIDs.map(StableID.init(rawValue:)) {
            if let summary = overlays.regionCollapse.summaries[anchored] {
                regions.insert(summary.regionID)
            } else {
                nodes.insert(anchored)
            }
        }
        return (nodes, regions)
    }

    /// The expanded regions that close with `region`: itself and the expanded regions inside it.
    private func expandedRegionIDs(closingWith region: FlowRegion, among regions: [FlowRegion]) -> Set<StableID> {
        let members = Set(region.nodeIDs)
        let expanded = overlays.regionCollapse.expandedRegionIDs
        let inside = regions.filter { expanded.contains($0.id) && members.isSuperset(of: $0.nodeIDs) }.map(\.id)
        return Set(inside).union([region.id])
    }
}
