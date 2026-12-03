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
    /// The displayed function's path delta, when the path report covers the displayed report.
    var currentPathDelta: FlowPathDelta? {
        guard let paths = overlays.paths, let currentReport, let currentFunction,
              paths.base == currentReport.base, paths.target == currentReport.target
        else { return nil }
        return paths.functions.first { $0.id == currentFunction.id }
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
        let shown = highlightedPathNodeIDs()
        overlays.paths = report
        reloadPathsMenu()
        drawPathChange(from: shown)
    }

    func applyHighlightedPath(_ id: String?) {
        let change = id.flatMap { id in currentPathDelta?.paths.first { $0.id.rawValue == id } }
        if change != nil, armedSliceDirection != nil {
            applySlice(nil)
        }
        let shown = highlightedPathNodeIDs()
        overlays.highlightedPathID = change?.id.rawValue
        drawPathChange(from: shown)
    }

    /// Draws a change of the highlighted path's nodes from `shown`. Collapse Unchanged keeps the path's nodes out of
    /// its summaries, so while it is on Delta is drawn again; otherwise only the emphasis changes.
    private func drawPathChange(from shown: Set<StableID>?) {
        if overlays.collapsesUnchanged, highlightedPathNodeIDs() != shown {
            redrawDeltaOverlays()
        } else {
            updateSliceFocus()
        }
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
    /// displayed function changed, drops a highlight the function does not list or that a slice replaced, selects
    /// the highlighted path's item and emphasizes its edges. The slice focus calls it first, after every change of
    /// function, presentation, slice or walkthrough. It reports nothing; the caller reports the state it leaves.
    func syncPathOverlay() {
        if listedPathsMenuKey != currentPathsMenuKey {
            reloadPathsMenu()
        }
        if overlays.highlightedPathID != nil, highlightedPathChange == nil || armedSliceDirection != nil {
            overlays.highlightedPathID = nil
        }
        let item = overlays.highlightedPathID.flatMap { id in
            pathsPopUp.itemArray.firstIndex { ($0.representedObject as? String) == id }
        }
        pathsPopUp.selectItem(at: item ?? 0)
        graphView.emphasizeEdges(withStableIDs: highlightedPathEdgeIDs().map { Set($0.map(\.rawValue)) })
    }
}

/// One step of a path to the next, as an edge's endpoints.
struct ReviewPathHop: Hashable {
    let source: StableID
    let target: StableID
}
