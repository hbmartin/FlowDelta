import AppKit
import FlowDeltaCore
import FlowDeltaLayout
import OSLog

/// Which collapsed regions the reviewer opened, and the summaries the Delta graph draws.
struct ReviewRegionCollapseState: Hashable {
    /// The function the expanded regions belong to.
    var functionID: StableID?
    var entityID: StableID?
    /// Regions the reviewer expanded. They stay open until Collapse Unchanged is turned off or the function changes.
    var expandedRegionIDs: Set<StableID> = []
    /// The summaries of the Delta graph last drawn, by summary node ID.
    var summaries: [StableID: FlowCollapsedRegion] = [:]
    /// Overrides the system's Reduce Motion setting for expanding a summary; nil follows the system.
    var reducesMotion: Bool?
}

/// Region collapse: while Collapse Unchanged is on, the Delta graph folds each maximal unchanged region into a summary
/// node. Return, a double-click, the node menu or the summary's accessibility action expands it again; it stays open
/// for that function until Collapse Unchanged is turned off or another function is shown. The selection, the
/// walkthrough step's nodes and the highlighted path never collapse.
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

    /// Expands the summary node, animating its nodes out of it unless Reduce Motion is on, and selects the region's
    /// entry. Returns false when the node is not a summary on screen.
    @discardableResult
    func expandSummary(withStableID stableID: String) -> Bool {
        guard isCollapsedSummary(stableID),
              let summary = overlays.regionCollapse.summaries[StableID(rawValue: stableID)]
        else { return false }
        Self.logger.info("Expanding the collapsed \(summary.construct, privacy: .public)")
        overlays.regionCollapse.expandedRegionIDs.insert(summary.regionID)
        let animates = !reducesMotion
        if animates {
            stageExpansion(of: summary)
        }
        withoutReportingChanges {
            renderCurrentMode(animated: animates, restoring: summary.entryID.rawValue)
        }
        reportStateChange(.user)
        return true
    }

    /// Collapses again the innermost region the reviewer expanded around a node, and selects its summary. Returns
    /// false when no expanded region around the node would collapse.
    @discardableResult
    func collapseExpandedRegion(containing stableID: String) -> Bool {
        guard let region = expandedRegion(containing: stableID) else { return false }
        Self.logger.info("Collapsing an expanded \(region.kind.rawValue, privacy: .public) region again")
        overlays.regionCollapse.expandedRegionIDs.remove(region.id)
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
        guard presentation == .delta, overlays.collapsesUnchanged, !expanded.isEmpty, let currentFunction,
              graphView.containsNode(withStableID: stableID), !isCollapsedSummary(stableID)
        else { return nil }
        let regions = FlowGraphCollapse.regions(of: currentFunction)
        let protected = protectedNodeIDs(in: currentProjection?.graph, includingSelection: false)
        return regions
            .filter { expanded.contains($0.id) && $0.nodeIDs.contains(id) }
            .sorted { ($0.nodeIDs.count, $0.id) < ($1.nodeIDs.count, $1.id) }
            .first { region in
                FlowGraphCollapse(
                    currentFunction,
                    protecting: protected,
                    expandedRegionIDs: expanded.subtracting([region.id]),
                    regions: regions
                ).collapsedRegionIDs.contains(region.id)
            }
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

    // MARK: Private

    private var reducesMotion: Bool {
        overlays.regionCollapse.reducesMotion ?? ReviewViewComponents.prefersReducedMotion
    }

    /// The collapse of the displayed function, or nil when Collapse Unchanged is off. Expanded regions are forgotten
    /// when it is off or the function changed.
    private func regionCollapse(for projection: FunctionDeltaProjection) -> FlowGraphCollapse? {
        guard overlays.collapsesUnchanged, let function = currentFunction, function.id == projection.graph.entityID
        else {
            overlays.regionCollapse.expandedRegionIDs = []
            overlays.regionCollapse.functionID = nil
            overlays.regionCollapse.entityID = nil
            return nil
        }
        if overlays.regionCollapse.functionID != function.id
            || overlays.regionCollapse.entityID != function.entityChange.entityID
        {
            overlays.regionCollapse.expandedRegionIDs = []
            overlays.regionCollapse.functionID = function.id
            overlays.regionCollapse.entityID = function.entityChange.entityID
        }
        return FlowGraphCollapse(
            function,
            protecting: protectedNodeIDs(in: projection.graph, includingSelection: true),
            expandedRegionIDs: overlays.regionCollapse.expandedRegionIDs
        )
    }

    /// The nodes no region may hide: the selection, the walkthrough step's nodes and the ends of its edges in
    /// `graph`, and the highlighted path.
    private func protectedNodeIDs(in graph: ControlFlowGraph?, includingSelection: Bool) -> Set<StableID> {
        var protected = highlightedPathNodeIDs() ?? []
        if includingSelection, let selected = graphView.selectedStableID {
            protected.insert(StableID(rawValue: selected))
        }
        if let walkthroughIndex, walkthroughSteps.indices.contains(walkthroughIndex) {
            let step = walkthroughSteps[walkthroughIndex]
            protected.formUnion(step.nodeIDs + step.affectedNodeIDs)
            let edgeIDs = Set(step.edgeIDs ?? [])
            for edge in graph?.edges ?? [] where edgeIDs.contains(edge.id) {
                protected.formUnion([edge.source, edge.target])
            }
        }
        return protected
    }

    /// Draws the graph as it will look expanded, with the summary's nodes still inside its frame, so the next
    /// animated display moves them out of it.
    private func stageExpansion(of summary: FlowCollapsedRegion) {
        guard let function = currentFunction, let collapsedLayout = currentLayout,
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
            edges: [],
            entryID: next.graph.entryID,
            exitID: next.graph.exitID,
            errorExitID: next.graph.errorExitID
        )
        var stagedDecorations = decorations(for: next)
        stagedDecorations[summary.id] = summary.decoration
        let stagedLayout = GraphLayoutResult(
            nodeFrames: frames,
            edgeRoutes: [:],
            contentSize: collapsedLayout.contentSize,
            ranks: [:]
        )
        graphView.display(graph: staged, layout: stagedLayout, decorations: stagedDecorations)
    }
}
