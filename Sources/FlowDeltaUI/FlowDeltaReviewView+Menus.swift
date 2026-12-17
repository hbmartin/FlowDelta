import AppKit
import FlowDeltaCore
import OSLog

/// Graph node context menus. FlowDeltaCore's FlowNodeMenu decides the commands; this builds and performs them.
extension FlowDeltaReviewView {
    /// The context menu for a node of the main graph, as a secondary click would show it.
    public func contextMenu(forNodeWithStableID stableID: String) -> NSMenu? {
        graphView.menuForNode(withStableID: stableID)
    }

    public func flowGraphView(_ view: FlowGraphView, menuForNodeWithStableID stableID: String) -> NSMenu? {
        let id = StableID(rawValue: stableID)
        let callNode = callNodesByID[id]
        let target = NodeMenuTarget(stableID: stableID, graph: view)
        let location = callNode.flatMap(callLocation(of:)) ?? flowLocation(of: id, in: view)
        let context = FlowNodeMenuContext(
            presentation: presentation,
            isCallNode: callNode != nil,
            hasSourceLocation: location != nil,
            isSliceActive: sliceControlsAvailable && armedSliceDirection != nil,
            hasReviewableFunction: callNode.flatMap { reviewRow(forCallNode: $0.id) } != nil,
            isCollapsedSummary: view === graphView && isCollapsedSummary(stableID),
            canCollapseRegion: view === graphView && expandedRegion(containing: stableID) != nil,
            canExplain: explainableNodeID(stableID, in: view) != nil
        )
        let menu = NSMenu(title: "Flow Node")
        menu.autoenablesItems = false
        for command in FlowNodeMenu.commands(for: context) {
            guard let command else {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(
                title: Self.title(of: command),
                action: #selector(performNodeCommand(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = FlowNodeCommand.allCases.firstIndex(of: command) ?? 0
            item.representedObject = target
            item.identifier = NSUserInterfaceItemIdentifier("FlowDelta.Review.NodeMenu.\(command.rawValue)")
            if command == .explain {
                // ⌘I explains the focused graph's selection; the menu shows the shortcut.
                item.keyEquivalent = "i"
                item.keyEquivalentModifierMask = .command
            }
            menu.addItem(item)
        }
        let extra = delegate?.flowDeltaReviewView(self, menuItemsForNodeWithStableID: stableID) ?? []
        if !extra.isEmpty {
            menu.addItem(.separator())
            for item in extra {
                // A host may hand back the same items for every menu; an item can only be in one menu at a time.
                menu.addItem(item.menu == nil ? item : (item.copy() as? NSMenuItem) ?? NSMenuItem())
            }
        }
        Self.logger
            .debug("Built a context menu with \(menu.numberOfItems) items for node \(stableID, privacy: .public)")
        return menu
    }

    @objc func performNodeCommand(_ sender: NSMenuItem) {
        guard FlowNodeCommand.allCases.indices.contains(sender.tag),
              let target = sender.representedObject as? NodeMenuTarget
        else { return }
        let command = FlowNodeCommand.allCases[sender.tag]
        let id = StableID(rawValue: target.stableID)
        let graph = target.graph ?? graphView
        Self.logger
            .info(
                "Performing node command \(command.rawValue, privacy: .public) on \(target.stableID, privacy: .public)"
            )
        switch command {
        case .reviewFunction:
            guard let row = reviewRow(forCallNode: id) else { return }
            withoutReportingChanges {
                modeControl.selectedSegment = FlowReviewPresentation.delta.segmentIndex
                tableView.selectRowIndexes([row], byExtendingSelection: false)
                tableView.scrollRowToVisible(row)
                rows[row].entity.map(show(row:))
            }
        case .showSource:
            graph.selectNode(withStableID: target.stableID)
            flowGraphView(graph, didSelectNodeWithStableID: target.stableID)
            window?.makeFirstResponder(sourceView.textView)
        case .forwardSlice, .backwardSlice:
            guard canSlice, graph === graphView, graph.containsNode(withStableID: target.stableID) else { return }
            withoutReportingChanges {
                endWalkthroughSilently()
                graph.selectNode(withStableID: target.stableID)
                flowGraphView(graph, didSelectNodeWithStableID: target.stableID)
                applySlice(command == .forwardSlice ? .forward : .backward)
            }
            reportUserPreference(.slice(armedSliceDirection))
            return
        case .clearSlice:
            guard sliceControlsAvailable, armedSliceDirection != nil else { return }
            applySlice(nil)
            reportUserPreference(.slice(nil))
            return
        case .copyLabel:
            copy(callNodesByID[id]?.name ?? flowNode(id, in: graph)?.node.label)
        case .copyLocation:
            copy(callNodesByID[id].flatMap(callLocation(of:)) ?? flowLocation(of: id, in: graph))
        case .expandRegion, .collapseRegion:
            performRegionCommand(command, on: target.stableID, in: graph)
            return
        case .explain:
            explainNode(withStableID: target.stableID, in: graph)
            return
        }
        reportStateChange(.user)
    }

    /// Expands a summary or collapses its region again. Both report their own state change.
    private func performRegionCommand(_ command: FlowNodeCommand, on stableID: String, in graph: FlowGraphView) {
        guard graph === graphView else { return }
        if command == .expandRegion {
            expandSummary(withStableID: stableID)
        } else {
            collapseExpandedRegion(containing: stableID)
        }
    }

    private static func title(of command: FlowNodeCommand) -> String {
        switch command {
        case .reviewFunction: "Review Function"
        case .showSource: "Show Source"
        case .forwardSlice: "Forward Slice from Here"
        case .backwardSlice: "Backward Slice from Here"
        case .clearSlice: "Clear Slice"
        case .copyLabel: "Copy Label"
        case .copyLocation: "Copy Location"
        case .expandRegion: "Expand Region"
        case .collapseRegion: "Collapse Region"
        case .explain: "Explain Change…"
        }
    }

    func copy(_ text: String?) {
        guard let text else { return }
        if let pasteboardWriter {
            pasteboardWriter(text)
            return
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// The triage row of the function a call node stands for.
    private func reviewRow(forCallNode id: StableID) -> Int? {
        guard let identities = callNodeIdentities else { return nil }
        return rows.firstIndex {
            guard let change = $0.entity?.function?.entityChange else { return false }
            return identities.node(for: change) == id
        }
    }

    private func callLocation(of node: CallGraphNode) -> String? {
        guard let path = node.path, let range = node.range else { return nil }
        return FlowNodeMenu.location(path: path, range: range)
    }

    /// The flow node as the given graph draws it, and whether it is the base's: the base side in the before graph,
    /// otherwise the target side, or the other side when the node has none there.
    private func flowNode(_ id: StableID, in graph: FlowGraphView) -> (node: FlowNode, isBase: Bool)? {
        guard let projection = currentProjection else { return nil }
        let delta = projection.nodeDeltas[id]
            ?? projection.nodeDeltas.values.first { $0.old?.id == id || $0.new?.id == id }
        guard let delta else { return nil }
        let prefersBase = graph === graphView && presentation == .beforeAfter
        if prefersBase, let old = delta.old {
            return (old, true)
        }
        return delta.new.map { ($0, false) } ?? delta.old.map { ($0, true) }
    }

    /// Where a flow node is: its range in the path of its own side, which a rename changed.
    private func flowLocation(of id: StableID, in graph: FlowGraphView) -> String? {
        guard let file = currentFile, let drawn = flowNode(id, in: graph),
              let range = drawn.node.sourceRanges.first
        else { return nil }
        let path = (drawn.isBase ? file.comparison.old : file.comparison.new)?.path ?? file.path
        return FlowNodeMenu.location(path: path, range: range)
    }
}

/// Which node, in which graph, a menu item acts on.
private final class NodeMenuTarget: NSObject {
    let stableID: String
    weak var graph: FlowGraphView?

    init(stableID: String, graph: FlowGraphView) {
        self.stableID = stableID
        self.graph = graph
    }
}
