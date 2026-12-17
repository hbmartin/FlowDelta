import AppKit
import FlowDeltaCore
import OSLog

/// The noise dial, concern grouping and walkthrough: the typed host API and the controls that drive them.
public extension FlowDeltaReviewView {
    var noise: FlowNoisePolicy {
        noisePolicy
    }

    var groupsByConcern: Bool {
        groupsByConcernEnabled
    }

    /// The walkthrough's steps for the displayed report, or empty when no walkthrough is running.
    var activeWalkthroughSteps: [FlowWalkthroughStep] {
        walkthroughIndex == nil ? [] : walkthroughSteps
    }

    /// How many node changes the noise policy shows as unchanged in the displayed report.
    var hiddenNoiseCount: Int {
        currentReport.map { FlowNoiseFilter.hiddenNodeCount(noisePolicy, in: $0) } ?? 0
    }

    var isTangledBannerVisible: Bool {
        !tangledBanner.isHidden
    }

    func setNoise(_ policy: FlowNoisePolicy) {
        performHostChange { applyNoise(policy) }
    }

    func setGroupsByConcern(_ grouped: Bool) {
        performHostChange { applyGrouping(grouped) }
    }

    /// Starts a walkthrough at its first step. A report with no visible changes has no steps.
    func startWalkthrough() {
        performHostChange { beginWalkthrough() }
    }

    func showWalkthroughStep(at index: Int) {
        performHostChange { moveWalkthrough(to: index) }
    }

    func showNextWalkthroughStep() {
        performHostChange { moveWalkthrough(to: (walkthroughIndex ?? -1) + 1) }
    }

    func showPreviousWalkthroughStep() {
        performHostChange { moveWalkthrough(to: (walkthroughIndex ?? 1) - 1) }
    }

    func endWalkthrough() {
        performHostChange { endWalkthroughSilently() }
    }
}

extension FlowDeltaReviewView {
    // MARK: Controls

    @objc func noisePopUpChanged(_ sender: NSPopUpButton) {
        guard FlowNoisePolicy.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        withoutReportingChanges { applyNoise(FlowNoisePolicy.allCases[sender.indexOfSelectedItem]) }
        reportUserPreference(.noise(noisePolicy))
    }

    @objc func showHiddenNoise(_: NSButton) {
        withoutReportingChanges { applyNoise(.showAll) }
        reportUserPreference(.noise(noisePolicy))
    }

    @objc func groupCheckboxChanged(_ sender: NSButton) {
        withoutReportingChanges { applyGrouping(sender.state == .on) }
        reportUserPreference(.groupByConcern(groupsByConcernEnabled))
    }

    @objc func groupFromBanner(_: NSButton) {
        withoutReportingChanges { applyGrouping(true) }
        reportUserPreference(.groupByConcern(groupsByConcernEnabled))
    }

    @objc func walkthroughButtonPressed(_: NSButton) {
        beginWalkthrough()
        reportStateChange(.user)
    }

    @objc func walkthroughPrevious(_: NSButton) {
        moveWalkthrough(to: (walkthroughIndex ?? 1) - 1)
        reportStateChange(.user)
    }

    @objc func walkthroughNext(_: NSButton) {
        moveWalkthrough(to: (walkthroughIndex ?? -1) + 1)
        reportStateChange(.user)
    }

    @objc func walkthroughDone(_: NSButton) {
        endWalkthroughSilently()
        reportStateChange(.user)
    }

    // MARK: Noise and grouping

    func applyNoise(_ policy: FlowNoisePolicy) {
        guard policy != noisePolicy else { return }
        Self.logger.info("Review noise policy is now \(policy.rawValue, privacy: .public)")
        noisePolicy = policy
        endWalkthroughSilently()
        reshowSelectedRow()
        updateReviewControls()
    }

    func applyGrouping(_ grouped: Bool) {
        guard grouped != groupsByConcernEnabled else { return }
        Self.logger.info("Review triage grouping by concern is now \(grouped ? "on" : "off", privacy: .public)")
        groupsByConcernEnabled = grouped
        // Steps follow triage order, which regrouping changes.
        endWalkthroughSilently()
        let selectedID = rows.indices.contains(tableView.selectedRow) ? rows[tableView.selectedRow].entity?.change
            .entityID : nil
        isRegroupingTriage = true
        defer { isRegroupingTriage = false }
        rebuildTriageRows()
        if let row = rows.firstIndex(where: { $0.entity?.change.entityID == selectedID && selectedID != nil }) {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            rows[row].entity.map(show(row:))
        }
        updateReviewControls()
    }

    /// Rebuilds the triage list from the displayed report, with group rows when grouping is on.
    func rebuildTriageRows() {
        guard let currentReport else {
            rows = []
            tableView.reloadData()
            return
        }
        let sections = FlowTriage.sections(for: currentReport, groupsByConcern: groupsByConcernEnabled)
        rows = sections.flatMap { section -> [TriageRow] in
            let heading = section.title.map { [TriageRow.group(title: $0, kind: section.kind)] } ?? []
            return heading + section.entries.map(TriageRow.entity)
        }
        tableView.reloadData()
    }

    private func reshowSelectedRow() {
        let row = tableView.selectedRow
        guard rows.indices.contains(row), let entry = rows[row].entity else { return }
        show(row: entry)
    }

    /// Brings the header controls, the hidden-noise link and the tangled banner up to date.
    func updateReviewControls() {
        noisePopUp.selectItem(at: FlowNoisePolicy.allCases.firstIndex(of: noisePolicy) ?? 0)
        groupCheckbox.state = groupsByConcernEnabled ? .on : .off
        groupCheckbox.isEnabled = currentReport?.concerns != nil
        let hidden = hiddenNoiseCount
        hiddenNoiseButton.isHidden = hidden == 0
        hiddenNoiseButton.attributedTitle = NSAttributedString(
            string: "\(hidden) hidden — Show",
            attributes: [
                .foregroundColor: NSColor.linkColor,
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
        )
        hiddenNoiseButton.setAccessibilityLabel("\(hidden) noise changes hidden. Show all changes.")
        let behavioral = (currentReport?.concerns ?? []).count { $0.kind == .behavioral }
        tangledBanner.isHidden = groupsByConcernEnabled || currentReport?.isTangled != true
        tangledBanner.messageLabel.stringValue = "This revision mixes \(behavioral) separate behavioral concerns."
        walkthroughButton.isEnabled = currentReport != nil
        updateOverlayControls()
    }

    // MARK: Walkthrough

    /// The nodes the walkthrough step on screen emphasizes, or nil when none is.
    var currentWalkthroughEmphasis: Set<String>? {
        guard presentation == .delta, let walkthroughIndex, walkthroughSteps.indices.contains(walkthroughIndex)
        else { return nil }
        let step = walkthroughSteps[walkthroughIndex]
        guard step.matches(currentFunction) else { return nil }
        let ids = Set(step.nodeIDs + step.affectedNodeIDs + walkthroughEdgeEndpoints(for: step).map(\.id))
        return ids.isEmpty ? nil : Set(ids.map(\.rawValue))
    }

    func beginWalkthrough() {
        let functions = rows.compactMap { $0.entity?.function }
        walkthroughSteps = FlowWalkthrough.steps(for: functions, policy: noisePolicy)
        let stepCount = walkthroughSteps.count
        Self.logger.info("Starting a walkthrough of \(stepCount) steps")
        guard !walkthroughSteps.isEmpty else {
            walkthroughIndex = nil
            walkthroughBar.isHidden = false
            walkthroughStepLabel.stringValue = "No steps"
            walkthroughBar.messageLabel.stringValue = "No changes are visible with the current noise setting."
            updateWalkthroughButtons()
            return
        }
        moveWalkthrough(to: 0)
    }

    /// Shows a step. Its selections are reported once, by the caller, after the bar shows the step.
    func moveWalkthrough(to index: Int) {
        guard walkthroughSteps.indices.contains(index) else { return }
        withoutReportingChanges { renderWalkthroughStep(at: index) }
    }

    private func renderWalkthroughStep(at index: Int) {
        if walkthroughIndex == nil {
            pauseSliceForWalkthrough()
        }
        walkthroughIndex = index
        let step = walkthroughSteps[index]
        if presentation != .delta {
            modeControl.selectedSegment = FlowReviewPresentation.delta.segmentIndex
        }
        if !step.matches(currentFunction),
           let row = rows.firstIndex(where: { step.matches($0.entity?.function) })
        {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            rows[row].entity.map(show(row:))
        } else {
            renderCurrentMode(animated: false)
        }
        showWalkthroughSource(for: step)
        graphView.emphasizeNodes(withStableIDs: currentWalkthroughEmphasis)
        walkthroughBar.isHidden = false
        let position = "Step \(index + 1) of \(walkthroughSteps.count)"
        walkthroughStepLabel.stringValue = position
        walkthroughBar.messageLabel.stringValue = step.narration
        walkthroughBar.messageLabel.toolTip = step.narration
        updateWalkthroughButtons()
        let stepCount = walkthroughSteps.count
        Self.logger.info("Showing walkthrough step \(index + 1) of \(stepCount)")
        NSAccessibility.post(
            element: walkthroughBar,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "\(position). \(step.functionName). \(step.narration)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    private func showWalkthroughSource(for step: FlowWalkthroughStep) {
        if step.kind == .declaration,
           let change = currentFunction?.entityChange,
           let entity = change.new ?? change.old
        {
            let usesTarget = change.new != nil
            let snapshot = currentReport?.files.lazy.compactMap { file in
                usesTarget ? file.comparison.new : file.comparison.old
            }.first { ExactPath.isSame($0.path, as: entity.path) }
            let start = entity.range.start
            let end = entity.body.range.start
            sourceView.display(snapshot, title: usesTarget ? "Target source" : "Base source")
            sourceView.highlight(start < end ? SourceRange(start: start, end: end) : entity.range)
        } else if let first = step.nodeIDs.first ?? walkthroughEdgeEndpoints(for: step).first?.id {
            let id = first.rawValue
            graphView.selectNode(withStableID: id)
            flowGraphView(graphView, didSelectNodeWithStableID: id)
            graphView.scrollNode(withStableIDToVisible: id)
        }
    }

    private func walkthroughEdgeEndpoints(for step: FlowWalkthroughStep) -> [FlowNode] {
        guard let ids = step.edgeIDs, let graph = currentProjection?.graph else { return [] }
        let edgeIDs = Set(ids)
        let endpoints = Set(graph.edges.filter { edgeIDs.contains($0.id) }.flatMap { [$0.source, $0.target] })
        return graph.nodes.filter { !$0.isStructural && endpoints.contains($0.id) }
    }

    /// Ends any walkthrough without reporting a state change.
    func endWalkthroughSilently(restoreSlice: Bool = true) {
        let wasRunning = walkthroughIndex != nil || !walkthroughBar.isHidden
        walkthroughIndex = nil
        walkthroughSteps = []
        walkthroughBar.isHidden = true
        if wasRunning {
            Self.logger.info("Ended the walkthrough")
            graphView.emphasizeNodes(withStableIDs: nil)
            if restoreSlice {
                restorePausedSlice()
            }
            updateSliceFocus()
        }
    }

    /// Ends a walkthrough when a selection shows a function outside its current step.
    func endWalkthroughIfOutsideStep(_ entry: ReviewRow) {
        guard let walkthroughIndex, walkthroughSteps.indices.contains(walkthroughIndex),
              !walkthroughSteps[walkthroughIndex].matches(entry.function)
        else { return }
        Self.logger.info("Ending the walkthrough because another entity was chosen")
        endWalkthroughSilently(restoreSlice: false)
    }

    private func updateWalkthroughButtons() {
        walkthroughPreviousButton.isEnabled = (walkthroughIndex ?? 0) > 0
        walkthroughNextButton.isEnabled = walkthroughIndex.map { $0 + 1 < walkthroughSteps.count } ?? false
    }
}

private extension FlowWalkthroughStep {
    func matches(_ function: FunctionFlowDelta?) -> Bool {
        guard let function else { return false }
        if let entityID {
            return function.entityChange.entityID == entityID
        }
        return function.id == functionID
    }
}
