import AppKit
import FlowDeltaCore

/// Explain Change…: a popover beside a node explaining why it is in the delta, as `flowdelta explain` would, under
/// the review's noise policy and with the coverage and paths the host supplied. The node menu, ⌘I on the focused
/// graph's selection and each node's Explain accessibility action open it. A line naming a node selects that node;
/// Escape closes it and returns focus to the graph.
extension FlowDeltaReviewView {
    /// The open popover's content, if any.
    var explanationController: ReviewExplanationController? {
        explanationPopover?.popover.contentViewController as? ReviewExplanationController
    }

    /// The delta ID of a node of `view` the review can explain: a control-flow node of the displayed function, in
    /// Delta or Before/After. Collapsed summaries, call nodes and placeholders cannot be explained. Each graph is
    /// matched on the IDs it draws: delta IDs in Delta, base IDs in Before/After's base graph and target IDs in its
    /// target graph, so a base and a target node that share an ID are never confused.
    func explainableNodeID(_ stableID: String, in view: FlowGraphView) -> StableID? {
        guard let function = currentFunction, !isCollapsedSummary(stableID) else { return nil }
        let id = StableID(rawValue: stableID)
        switch presentation {
        case .delta where view === graphView:
            return function.nodes.first { $0.id == id }?.id
        case .beforeAfter where view === graphView:
            return function.nodes.first { $0.old?.id == id }?.id
        case .beforeAfter where view === comparisonGraphView:
            return function.nodes.first { $0.new?.id == id }?.id
        default:
            return nil
        }
    }

    /// The explanation of a node of `view`, from the report as analyzed, under the noise policy and with the
    /// coverage and paths the host supplied for the displayed revisions.
    func explanation(ofNode stableID: String, in view: FlowGraphView) -> FlowExplanation? {
        guard let deltaID = explainableNodeID(stableID, in: view), let report = currentReport, let file = currentFile,
              let shown = currentFunction
        else { return nil }
        // Overloads may share function and node IDs; match the actual entity in the unfiltered report.
        guard let function = file.functionDeltas.first(where: {
            $0.id == shown.id && $0.entityChange.entityID == shown.entityChange.entityID
                && $0.nodes.contains { $0.id == deltaID }
        }) else { return nil }
        // Coverage or paths of another revision range say nothing about this report.
        let explainer = FlowExplainer(report: report, options: FlowExplainOptions(
            noise: noisePolicy,
            coverage: displayedCoverage,
            paths: displayedPathReport
        ))
        do {
            let side: FlowExplainSide? = presentation == .beforeAfter
                ? (view === graphView ? .base : .target)
                : nil
            return try explainer.explain(node: deltaID, in: function, of: file, side: side)
        } catch {
            Self.logger.error("Could not explain node \(stableID, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }

    /// Opens the Explain popover beside a node of `view`. Returns false when the node cannot be explained or is not
    /// in a window.
    @discardableResult
    func explainNode(withStableID stableID: String, in view: FlowGraphView) -> Bool {
        guard let explained = explanation(ofNode: stableID, in: view),
              let nodeView = view.nodeView(withStableID: stableID), nodeView.window != nil
        else { return false }
        closeExplanation(returningFocus: false)
        Self.logger.info("Explaining node \(stableID, privacy: .public)")
        if view.selectedStableID != stableID {
            view.choose(StableID(rawValue: stableID))
        }
        view.scrollNode(withStableIDToVisible: stableID)
        let controller = ReviewExplanationController(explanation: explained)
        controller.onSelectNode = { [weak self, weak view] id in
            self?.selectExplainedNode(id, from: view)
        }
        controller.onCopy = { [weak self] text in
            self?.copy(text)
        }
        controller.onClose = { [weak self] in
            self?.closeExplanation(returningFocus: true)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !reducesMotion
        popover.contentViewController = controller
        controller.onDidClose = { [weak self, weak popover] in
            if let popover, self?.explanationPopover?.popover === popover {
                self?.explanationPopover = nil
            }
        }
        popover.delegate = controller
        explanationPopover = (popover, view)
        popover.show(relativeTo: nodeView.bounds, of: nodeView, preferredEdge: .maxX)
        controller.view.window?.makeFirstResponder(controller.view)
        NSAccessibility.post(element: controller.view, notification: .layoutChanged)
        return true
    }

    /// Closes the Explain popover, if open, and with `returningFocus` gives the graph it explained a node of focus.
    func closeExplanation(returningFocus: Bool) {
        guard let (popover, graph) = explanationPopover else { return }
        explanationPopover = nil
        popover.close()
        guard returningFocus else { return }
        window?.makeFirstResponder(graph)
        if let nodeView = graph.selectedStableID.flatMap(graph.nodeView(withStableID:)) {
            NSAccessibility.post(element: nodeView, notification: .focusedUIElementChanged)
        }
    }

    /// ⌘I explains the selected node of the focused graph.
    func performExplainKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              event.charactersIgnoringModifiers == "i",
              let graph = window?.firstResponder as? FlowGraphView,
              graph === graphView || graph === comparisonGraphView,
              let stableID = graph.selectedStableID
        else { return false }
        return explainNode(withStableID: stableID, in: graph)
    }

    /// Gives each node of `view` the review can explain an Explain accessibility action, which selects the node as a
    /// press would and explains it. Call it after the graph is displayed.
    func decorateExplainActions(in view: FlowGraphView) {
        for id in view.activeNodeIDs {
            let stableID = id.rawValue
            guard explainableNodeID(stableID, in: view) != nil, let nodeView = view.nodeView(withStableID: stableID)
            else { continue }
            nodeView.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Explain") { [weak self, weak view] in
                    guard let self, let view, view.containsNode(withStableID: stableID) else { return false }
                    return explainNode(withStableID: stableID, in: view)
                }
            ])
        }
    }

    /// Selects a node an explanation names, as a click would, closing the popover. On Delta it expands the region
    /// hiding the node; on Before/After it prefers the side of the graph the explanation came from.
    private func selectExplainedNode(_ id: StableID, from view: FlowGraphView?) {
        closeExplanation(returningFocus: false)
        guard let node = currentFunction?.nodes.first(where: { $0.id == id }) else { return }
        let target: (graph: FlowGraphView, id: String)?
        switch presentation {
        case .delta:
            target = (graphView.containsNode(withStableID: id.rawValue) ? id.rawValue
                : revealDeltaNode(forStableID: id.rawValue)).map { (graphView, $0) }
        case .beforeAfter:
            let old = node.old.map { (graphView, $0.id.rawValue) }
            let new = node.new.map { (comparisonGraphView, $0.id.rawValue) }
            target = view === comparisonGraphView ? new ?? old : old ?? new
        case .calls:
            target = nil
        }
        guard let target, target.graph.containsNode(withStableID: target.id) else { return }
        Self.logger.info("Selecting node \(target.id, privacy: .public) from an explanation")
        target.graph.choose(StableID(rawValue: target.id), takeFocus: true)
        target.graph.scrollNode(withStableIDToVisible: target.id)
        if let nodeView = target.graph.nodeView(withStableID: target.id) {
            NSAccessibility.post(element: nodeView, notification: .focusedUIElementChanged)
        }
    }
}
