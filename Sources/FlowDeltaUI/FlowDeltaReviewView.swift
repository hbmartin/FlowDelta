import AppKit
import FlowDeltaCore
import FlowDeltaLayout
import Foundation
import OSLog

@MainActor
@objc(FDFlowDeltaReviewView)
public final class FlowDeltaReviewView: NSView, NSTableViewDataSource, NSTableViewDelegate, FlowGraphViewDelegate {
    static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "ReviewView")
    let header = SnowLeopardHeaderView()
    let revisionLabel = NSTextField(labelWithString: "FlowDelta")
    let summaryLabel = NSTextField(labelWithString: "No comparison loaded")
    let mainSplit = NSSplitView()
    let detailSplit = NSSplitView()
    let graphHostSplit = NSSplitView()
    let tableView = NSTableView()
    let graphScrollView = ReviewGraphScrollView()
    let comparisonGraphScrollView = ReviewGraphScrollView()
    let graphView = FlowGraphView()
    let comparisonGraphView = FlowGraphView()
    let sourceView = FlowSourceView()
    let functionLabel = NSTextField(labelWithString: "Select a function")
    let modeControl = NSSegmentedControl(
        labels: FlowReviewPresentation.segmentLabels,
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    let sliceButton = NSButton(checkboxWithTitle: "Slice", target: nil, action: nil)
    let sliceDirectionControl = NSSegmentedControl(
        labels: FlowSliceDirection.segmentLabels,
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    let noisePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    let groupCheckbox = NSButton(checkboxWithTitle: "Group by Concern", target: nil, action: nil)
    let hiddenNoiseButton = NSButton(title: "", target: nil, action: nil)
    let walkthroughButton = NSButton(title: "Walkthrough", target: nil, action: nil)
    let tangledBanner = ReviewInfoBar()
    let tangledGroupButton = NSButton(title: "Group by Concern", target: nil, action: nil)
    let walkthroughBar = ReviewInfoBar()
    let walkthroughPreviousButton = NSButton(title: "◀", target: nil, action: nil)
    let walkthroughNextButton = NSButton(title: "▶", target: nil, action: nil)
    let walkthroughStepLabel = NSTextField(labelWithString: "")
    let walkthroughDoneButton = NSButton(title: "Done", target: nil, action: nil)
    let fitButton = NSButton(title: "Fit", target: nil, action: nil)
    /// Zoom the graphs out or in one step, as ⌘− and ⌘+ do.
    let zoomOutButton = NSButton(title: "", target: nil, action: nil)
    let zoomInButton = NSButton(title: "", target: nil, action: nil)
    let collapseUnchangedButton = NSButton(checkboxWithTitle: "Collapse Unchanged", target: nil, action: nil)
    /// Picks the execution path to highlight. The paths overlay fills it in `reloadPathsMenu()`.
    let pathsPopUp: NSPopUpButton = {
        let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        popUp.cell = LineBreakingPopUpButtonCell(textCell: "", pullsDown: false)
        return popUp
    }()

    let coverageButton = NSButton(checkboxWithTitle: "Coverage", target: nil, action: nil)
    let detailHeader = ReviewChromeView()
    let layoutEngine = DominatorAnchoredLayout()
    var rows: [TriageRow] = []
    var isRegroupingTriage = false
    var noisePolicy: FlowNoisePolicy = .showAll
    var groupsByConcernEnabled = false
    var walkthroughSteps: [FlowWalkthroughStep] = []
    var walkthroughIndex: Int?
    var sliceArm: ReviewSliceArm?
    var currentReport: RevisionFlowDeltaReport? {
        didSet { callNodeIdentities = currentReport.map(CallNodeIdentity.init) }
    }

    var callNodeIdentities: CallNodeIdentity?
    var currentFunction: FunctionFlowDelta? {
        didSet { forgetExpandedRegions(ifLeaving: oldValue) }
    }

    var currentProjection: FunctionDeltaProjection?
    /// The overlays drawn on the Delta presentation.
    var overlays = ReviewOverlayState()
    var currentLayout: GraphLayoutResult?
    var currentFile: FileFlowDelta?
    var callNodesByID: [StableID: CallGraphNode] = [:]
    /// The open Explain popover and the graph whose node it explains.
    var explanationPopover: (popover: NSPopover, graph: FlowGraphView)?
    /// Follows review state changes and supplies extra graph node menu items.
    public weak var delegate: (any FlowDeltaReviewViewDelegate)?
    /// Where Copy Label and Copy Location put their text.
    public var pasteboard = NSPasteboard.general
    var pasteboardWriter: ((String) -> Void)?
    /// While above zero, state changes are reported once by whoever raised it, not as each update happens.
    var reportingSuspensionDepth = 0
    var lastReportedState: FlowReviewState?
    /// `hasCoverage` as the delegate last heard it. A new view has no coverage, so it starts false.
    var lastReportedCoverageAvailability = false
    /// Whether the detail pane's divider has been given its initial place; after that the panes hold their widths.
    var hasPlacedDetailDivider = false
    /// Whether the target graph was just shown and its pane still has to take half of the graph pane.
    var comparisonPaneNeedsEvenSplit = false
    /// The Delta graph's zoom while Before / After fits its graphs, so leaving Before / After restores it.
    var deltaZoom: (magnification: CGFloat, fitLimit: CGFloat?)?
    /// Overrides the system's Reduce Motion setting for every graph transition the review draws; nil follows the
    /// system.
    var reducesMotionOverride: Bool?

    /// Whether graph transitions are drawn at once rather than animated.
    var reducesMotion: Bool {
        reducesMotionOverride ?? ReviewViewComponents.prefersReducedMotion
    }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureView()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackgroundColor()
    }

    public func display(_ report: RevisionFlowDeltaReport) {
        performHostChange { show(report) }
    }

    private func show(_ report: RevisionFlowDeltaReport) {
        sliceArm = nil
        graphView.selectNode(withStableID: nil)
        currentReport = report
        endWalkthroughSilently()
        revisionLabel.stringValue = "\(ReviewViewComponents.short(report.base.value)) → \(ReviewViewComponents.short(report.target.value))"
        summaryLabel.stringValue = FlowReviewSummary.text(for: report)
        rebuildTriageRows()
        let rowCount = rows.count
        Self.logger.notice(
            "Displaying revision review with \(rowCount) triage rows and \(report.functionDeltas.count) function deltas"
        )
        if let row = rows.firstIndex(where: { $0.entity?.function != nil }) ?? rows
            .firstIndex(where: { $0.entity != nil })
        {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            rows[row].entity.map(show(row:))
        } else {
            clearDetail()
        }
        updateReviewControls()
    }

    public var triageRowCount: Int {
        rows.count
    }

    public var displayedFunctionName: String {
        functionLabel.stringValue
    }

    public var currentGraphNodeStableIDs: [String] {
        currentProjection?.graph.nodes.map(\.id.rawValue) ?? []
    }

    public var sourceBackedNodeStableIDs: [String] {
        currentProjection?.nodeDeltas.values
            .filter { ($0.new ?? $0.old)?.sourceRanges.isEmpty == false }
            .map(\.id.rawValue)
            .sorted() ?? []
    }

    /// The delta state each node of the displayed delta graph is drawn in, after the noise policy.
    public var displayedNodeStates: [String: DeltaState] {
        Dictionary(uniqueKeysWithValues: (currentProjection?.states ?? [:]).map { ($0.key.rawValue, $0.value) })
    }

    public var selectedGraphNodeStableID: String? {
        graphView.selectedStableID
    }

    public var emphasizedGraphNodeStableIDs: Set<String>? {
        graphView.emphasizedStableIDs
    }

    /// The presentation's raw value. Prefer `presentation`.
    public var reviewMode: Int {
        presentation.rawValue
    }

    public var comparisonGraphNodeCount: Int {
        comparisonGraphView.renderedNodeCount
    }

    public var renderedGraphNodeCount: Int {
        graphView.renderedNodeCount
    }

    public var renderedGraphNodeStableIDs: [String] {
        graphView.renderedStableIDs
    }

    public var comparisonGraphIsVisible: Bool {
        comparisonGraphScrollView.superview === graphHostSplit
    }

    public var nonCallableTriageRows: [Int] {
        rows.indices.filter { rows[$0].entity != nil && rows[$0].entity?.function == nil }
    }

    /// The rows that head a concern group, when the triage is grouped.
    public var triageGroupRows: [Int] {
        rows.indices.filter { rows[$0].entity == nil }
    }

    public func selectTriageRow(_ row: Int) {
        guard rows.indices.contains(row), let entity = rows[row].entity else { return }
        performHostChange {
            endWalkthroughIfOutsideStep(entity)
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            show(row: entity)
        }
    }

    public func selectGraphNode(withStableID stableID: String) {
        performHostChange {
            if graphView.containsNode(withStableID: stableID) {
                graphView.selectNode(withStableID: stableID)
                flowGraphView(graphView, didSelectNodeWithStableID: stableID)
            } else if let projectedID = revealDeltaNode(forStableID: stableID) {
                graphView.selectNode(withStableID: projectedID)
                flowGraphView(graphView, didSelectNodeWithStableID: projectedID)
            } else if comparisonGraphIsVisible, comparisonGraphView.containsNode(withStableID: stableID) {
                comparisonGraphView.selectNode(withStableID: stableID)
                flowGraphView(comparisonGraphView, didSelectNodeWithStableID: stableID)
            } else {
                graphView.selectNode(withStableID: nil)
                comparisonGraphView.selectNode(withStableID: nil)
                updateSliceFocus()
            }
            if let selectedID = graphView.selectedStableID {
                recordPausedSliceSelection(selectedID)
            }
        }
    }

    /// Selects the forward direction and shows or hides the slice. Prefer `setSlice(_:)`.
    public func setForwardSliceEnabled(_ enabled: Bool) {
        setSliceDirection(.forward, enabled: enabled)
    }

    /// Selects the backward direction and shows or hides the slice. Prefer `setSlice(_:)`.
    public func setBackwardSliceEnabled(_ enabled: Bool) {
        setSliceDirection(.backward, enabled: enabled)
    }

    /// The presentation as an integer. Prefer `setPresentation(_:)`; out-of-range values are ignored.
    public func setReviewMode(_ mode: Int) {
        guard let presentation = FlowReviewPresentation(rawValue: mode) else { return }
        setPresentation(presentation)
    }

    private func setSliceDirection(_ direction: FlowSliceDirection, enabled: Bool) {
        performHostChange {
            sliceDirectionControl.selectedSegment = direction.segmentIndex
            applySlice(enabled ? direction : nil)
        }
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    public func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        guard let entry = rows[row].entity else {
            guard case let .group(title, kind) = rows[row] else { return nil }
            return ReviewViewComponents.makeGroupCell(heading: TriageRow.heading(title: title, kind: kind), row: row)
        }
        guard let tableColumn else { return nil }
        let identifier = tableColumn.identifier
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView
            ?? ReviewViewComponents.makeCell(identifier: identifier)
        let value: String
        if identifier.rawValue == "change" {
            value = entry.change.kind.rawValue.capitalized
            cell.textField?.textColor = ReviewViewComponents.color(for: entry.change.kind)
            cell.textField?.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        } else {
            let entity = entry.change.new ?? entry.change.old
            value = entity?.qualifiedName ?? "<unknown>"
            cell.textField?.textColor = .labelColor
            cell.textField?.font = NSFont.systemFont(ofSize: 11)
        }
        cell.textField?.stringValue = value
        cell.textField?.toolTip = value
        return cell
    }

    public func tableView(_: NSTableView, isGroupRow row: Int) -> Bool {
        rows.indices.contains(row) && rows[row].entity == nil
    }

    public func tableView(_: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows.indices.contains(row) && rows[row].entity != nil
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isRegroupingTriage else { return }
        let row = tableView.selectedRow
        guard rows.indices.contains(row), let entry = rows[row].entity else { return }
        endWalkthroughIfOutsideStep(entry)
        show(row: entry)
        reportStateChange(.user)
    }

    public func flowGraphView(_ view: FlowGraphView, didSelectNodeWithStableID stableID: String) {
        defer { reportStateChange(.user) }
        // Before / After keeps one selection across its pair of graphs, so the review state names one node.
        if view === comparisonGraphView {
            graphView.selectNode(withStableID: nil)
        } else if view === graphView {
            comparisonGraphView.selectNode(withStableID: nil)
            if reportingSuspensionDepth == 0 {
                recordPausedSliceSelection(stableID)
            }
        }
        let id = StableID(rawValue: stableID)
        if let callNode = callNodesByID[id] {
            showSource(for: callNode)
            return
        }
        guard let currentProjection, let currentFile else { return }
        let nodeDelta = currentProjection.nodeDeltas[id]
            ?? currentProjection.nodeDeltas.values.first { $0.old?.id == id || $0.new?.id == id }
        guard let nodeDelta else { return }
        let usesTarget = view === comparisonGraphView ||
            (view === graphView && presentation != .beforeAfter && nodeDelta.new != nil)
        let snapshot = usesTarget ? currentFile.comparison.new : currentFile.comparison.old
        sourceView.display(snapshot, title: usesTarget ? "Target source" : "Base source")
        sourceView.highlight((usesTarget ? nodeDelta.new : nodeDelta.old)?.sourceRanges.first
            ?? (nodeDelta.new ?? nodeDelta.old)?.sourceRanges.first)
        Self.logger.debug("Selected flow node \(stableID, privacy: .public) for source synchronization")
        updateSliceFocus()
    }
}
