import AppKit
import FlowDeltaCore

/// The Paths overlay. The host supplies the displayed report's changed paths; the Paths pop-up lists the displayed
/// function's, and choosing one emphasizes its nodes and edges on Delta. A path and a slice are never drawn together:
/// choosing either clears the other. A running walkthrough draws its steps' emphasis instead of the path, which
/// returns when the walkthrough ends.
public extension FlowDeltaReviewView {
    /// The changed paths of the displayed report, or nil to drop them. Make them from the report as the review's
    /// noise policy shows it: `FlowPathDeltaReport(report: FlowNoiseFilter.apply(view.noise, to: report))`. Paths of
    /// another revision range are ignored.
    func setPathReport(_ report: FlowPathDeltaReport?) {
        performHostChange { applyPathReport(report) }
    }

    /// Highlights the displayed function's changed path with `id`, as choosing it from the Paths pop-up does, and
    /// clears any slice. Nil, or an ID the displayed function does not list, clears the highlight. To restore a saved
    /// `FlowReviewState.highlightedPathID`, supply the paths and show the function first.
    func setHighlightedPath(_ id: String?) {
        performHostChange { applyHighlightedPath(id) }
    }
}

/// What the Paths pop-up lists paths for: the displayed function of the displayed report.
struct ReviewPathsMenuKey: Hashable {
    let functionID: StableID?
    let entityID: StableID?
    let base: RevisionIdentity?
    let target: RevisionIdentity?
}

extension FlowDeltaReviewView {
    /// The host's path report, when it covers the displayed report's revisions.
    var displayedPathReport: FlowPathDeltaReport? {
        guard let paths = overlays.paths, let currentReport,
              paths.base == currentReport.base, paths.target == currentReport.target
        else { return nil }
        return paths
    }

    /// The displayed function's path delta, when the path report covers the displayed report. Functions that share
    /// the displayed function's ID, such as overloads that differ only in their return type, are told apart by their
    /// steps' node IDs.
    var currentPathDelta: FlowPathDelta? {
        guard let paths = displayedPathReport, let currentFunction else { return nil }
        let candidates = paths.functions.filter { $0.id == currentFunction.id }
        let nodeIDs = Set(currentFunction.nodes.map(\.id))
        return candidates.first { delta in
            delta.paths.contains { $0.steps.contains { nodeIDs.contains($0.nodeID) } }
        } ?? candidates.first { $0.paths.isEmpty }
    }

    /// The highlighted path, when the displayed function lists it.
    var highlightedPathChange: FlowPathChange? {
        guard let id = overlays.highlightedPathID else { return nil }
        return currentPathDelta?.paths.first { $0.id.rawValue == id }
    }

    /// The nodes the highlighted path runs through, or nil when Delta draws no path: none is highlighted, another
    /// presentation is on screen or a walkthrough is running.
    func highlightedPathNodeIDs() -> Set<StableID>? {
        guard presentation == .delta, walkthroughIndex == nil, let change = highlightedPathChange else { return nil }
        let headers = [change.terminal, change.oldTerminal].compactMap { $0?.headerID }
        return Set(change.steps.map(\.nodeID) + headers)
    }

    /// The control-flow edges of the Delta graph the highlighted path takes, or nil when no path is highlighted. The
    /// new path and the old path each take the edges between their consecutive steps, and the back edge to the
    /// header when they end at one.
    func highlightedPathEdgeIDs() -> Set<StableID>? {
        guard let nodes = highlightedPathNodeIDs(), let change = highlightedPathChange,
              let graph = currentProjection?.graph
        else { return nil }
        var hops = Set<ReviewPathHop>()
        let sides: [(steps: [StableID], terminal: FlowPathTerminal)] = [
            (change.kind == .removed ? [] : change.steps.filter { $0.presence != .old }.map(\.nodeID), change.terminal),
            (
                change.kind == .added ? [] : change.steps.filter { $0.presence != .new }.map(\.nodeID),
                change.oldTerminal ?? change.terminal
            )
        ]
        for side in sides {
            hops.formUnion(zip(side.steps, side.steps.dropFirst()).map { ReviewPathHop(source: $0, target: $1) })
            if side.terminal.kind == .loopBack, let header = side.terminal.headerID, let last = side.steps.last {
                hops.insert(ReviewPathHop(source: last, target: header))
            }
        }
        return Set(graph.edges.filter { edge in
            edge.kind != .dataDependency && nodes.contains(edge.source)
                && hops.contains(ReviewPathHop(source: edge.source, target: edge.target))
        }.map(\.id))
    }

    // MARK: Controls

    @objc func pathsPopUpChanged(_ sender: NSPopUpButton) {
        let id = sender.selectedItem?.representedObject as? String
        withoutReportingChanges { applyHighlightedPath(id) }
        reportStateChange(.user)
    }

    func applyPathReport(_ report: FlowPathDeltaReport?) {
        overlays.paths = report
        reloadPathsMenu()
        updateSliceFocus()
    }

    func applyHighlightedPath(_ id: String?) {
        let change = id.flatMap { id in currentPathDelta?.paths.first { $0.id.rawValue == id } }
        if change != nil, armedSliceDirection != nil {
            applySlice(nil)
        }
        overlays.highlightedPathID = change?.id.rawValue
        updateSliceFocus()
    }

    /// What the Paths pop-up should list paths for now.
    var currentPathsMenuKey: ReviewPathsMenuKey {
        ReviewPathsMenuKey(
            functionID: currentFunction?.id,
            entityID: currentFunction?.entityChange.entityID,
            base: currentReport?.base,
            target: currentReport?.target
        )
    }

    /// What the Paths pop-up lists paths for, as its first item records it.
    var listedPathsMenuKey: ReviewPathsMenuKey? {
        pathsPopUp.itemArray.first?.representedObject as? ReviewPathsMenuKey
    }

    /// Brings the Paths overlay up to date after the review changed what it shows: reloads the pop-up when the
    /// displayed function changed, drops a highlight the function does not list or that a slice replaced, draws
    /// Delta again when Collapse Unchanged folded it around other path nodes, selects the highlighted path's item and
    /// emphasizes its edges. The slice focus calls it first, after every change of function, presentation, slice,
    /// path or walkthrough. It reports nothing; the caller reports the state it leaves.
    func syncPathOverlay() {
        if listedPathsMenuKey != currentPathsMenuKey {
            reloadPathsMenu()
        }
        if overlays.highlightedPathID != nil, highlightedPathChange == nil || armedSliceDirection != nil {
            overlays.highlightedPathID = nil
        }
        guard !redrawForPathFold() else { return }
        let item = overlays.highlightedPathID.flatMap { id in
            pathsPopUp.itemArray.firstIndex { ($0.representedObject as? String) == id }
        }
        pathsPopUp.selectItem(at: item ?? 0)
        describeChosenPath()
        graphView.emphasizeEdges(withStableIDs: highlightedPathEdgeIDs().map { Set($0.map(\.rawValue)) })
    }

    /// Collapse Unchanged keeps the highlighted path's nodes unfolded when Delta is drawn. Once the graph was drawn,
    /// the path's nodes can change without a drawing: a walkthrough starts or ends, a slice replaces the path, or
    /// another path is chosen. Then Delta is drawn again, so the regions the path runs through unfold and the others
    /// fold, and this returns true. The nodes are recorded first, so the drawing does not draw again. Nothing is
    /// recorded while nothing folds.
    private func redrawForPathFold() -> Bool {
        guard overlays.collapsesUnchanged, presentation == .delta, currentFunction != nil else {
            overlays.drawnPath = ReviewDrawnPath()
            return false
        }
        let drawn = ReviewDrawnPath(
            display: graphView.displayCount,
            function: currentPathsMenuKey,
            nodeIDs: highlightedPathNodeIDs()
        )
        guard overlays.drawnPath.display == drawn.display else {
            overlays.drawnPath = drawn
            return false
        }
        // Another function is about to be drawn, with its own path.
        guard overlays.drawnPath.function == drawn.function, overlays.drawnPath.nodeIDs != drawn.nodeIDs else {
            return false
        }
        overlays.drawnPath = drawn
        // The drawing ends by synchronizing the overlay again.
        withoutReportingChanges { redrawDeltaOverlays() }
        return true
    }
}

/// The highlighted path's nodes Collapse Unchanged kept unfolded when the graph was last drawn: which drawing that
/// was, for which function, and the nodes.
struct ReviewDrawnPath: Hashable {
    var display = 0
    var function: ReviewPathsMenuKey?
    var nodeIDs: Set<StableID>?
}

/// One step of a path to the next, as an edge's endpoints.
struct ReviewPathHop: Hashable {
    let source: StableID
    let target: StableID
}
