import AppKit
import FlowDeltaCore
import OSLog

struct ReviewSliceArm {
    enum Selection {
        case current
        case paused(String?)
    }

    let functionID: StableID
    let entityID: StableID?
    let direction: FlowSliceDirection
    var selection: Selection

    func belongs(to function: FunctionFlowDelta?) -> Bool {
        function?.id == functionID && function?.entityChange.entityID == entityID
    }
}

/// Where each presentation sits in the presentation control. Raw values are the public, saved encoding; segment
/// indexes only place the control's segments.
extension FlowReviewPresentation {
    /// The presentation shown by the segment at `segmentIndex`, or nil for a position with no segment.
    init?(segmentIndex: Int) {
        guard let presentation = Self.allCases.first(where: { $0.segmentIndex == segmentIndex }) else { return nil }
        self = presentation
    }

    var segmentIndex: Int {
        switch self {
        case .delta: 0
        case .beforeAfter: 1
        case .calls: 2
        }
    }

    var segmentLabel: String {
        switch self {
        case .delta: "Delta"
        case .beforeAfter: "Before / After"
        case .calls: "Calls"
        }
    }

    /// The control's labels, in segment order.
    static var segmentLabels: [String] {
        allCases.sorted { $0.segmentIndex < $1.segmentIndex }.map(\.segmentLabel)
    }
}

/// Where each slice direction sits in the slice direction control.
extension FlowSliceDirection {
    /// The direction chosen by the segment at `segmentIndex`, or nil for a position with no segment.
    init?(segmentIndex: Int) {
        guard let direction = Self.allCases.first(where: { $0.segmentIndex == segmentIndex }) else { return nil }
        self = direction
    }

    var segmentIndex: Int {
        switch self {
        case .forward: 0
        case .backward: 1
        }
    }

    var segmentLabel: String {
        switch self {
        case .forward: "Forward"
        case .backward: "Backward"
        }
    }

    /// The control's labels, in segment order.
    static var segmentLabels: [String] {
        allCases.sorted { $0.segmentIndex < $1.segmentIndex }.map(\.segmentLabel)
    }
}

/// The typed host API: the review's observable state, its setters and change reporting.
public extension FlowDeltaReviewView {
    var presentation: FlowReviewPresentation {
        FlowReviewPresentation(segmentIndex: modeControl.selectedSegment) ?? .delta
    }

    /// The direction of the slice on screen, or nil when the review draws none.
    var sliceDirection: FlowSliceDirection? {
        guard sliceOrigin != nil else { return nil }
        return armedSliceDirection
    }

    var state: FlowReviewState {
        FlowReviewState(
            presentation: presentation,
            slice: sliceDirection,
            selectedFunctionName: currentFunction?.displayName,
            selectedNodeStableID: reportedGraphSelection
                ?? (comparisonGraphIsVisible ? comparisonGraphView.selectedStableID : nil),
            noise: noisePolicy,
            groupsByConcern: groupsByConcernEnabled,
            walkthroughStep: walkthroughIndex,
            collapsesUnchanged: overlays.collapsesUnchanged ? true : nil,
            showsCoverage: overlays.showsCoverage ? true : nil,
            highlightedPathID: overlays.highlightedPathID
        )
    }

    func setPresentation(_ presentation: FlowReviewPresentation) {
        performHostChange {
            modeControl.selectedSegment = presentation.segmentIndex
            renderCurrentMode(animated: false)
        }
    }

    /// Arms a slice in `direction` for the current function, or clears it with nil. Only Delta draws the slice.
    func setSlice(_ direction: FlowSliceDirection?) {
        performHostChange { applySlice(direction) }
    }

    /// Collapses the fully unchanged regions of the Delta graph into summary nodes, or expands them again.
    func setCollapsesUnchanged(_ collapses: Bool) {
        performHostChange { applyCollapsesUnchanged(collapses) }
    }

    /// Marks untested changes on the Delta graph. The choice holds while the review has no coverage, and takes
    /// effect once it has some.
    func setShowsCoverage(_ shows: Bool) {
        performHostChange { applyShowsCoverage(shows) }
    }
}

extension FlowDeltaReviewView {
    var canSlice: Bool {
        presentation == .delta && currentFunction != nil
    }

    var sliceControlsAvailable: Bool {
        canSlice && walkthroughIndex == nil
    }

    var armedSliceDirection: FlowSliceDirection? {
        guard let sliceArm, sliceArm.belongs(to: currentFunction) else { return nil }
        return sliceArm.direction
    }

    var preferredSliceDirection: FlowSliceDirection {
        FlowSliceDirection(segmentIndex: sliceDirectionControl.selectedSegment) ?? .forward
    }

    func applySlice(_ direction: FlowSliceDirection?) {
        if let direction {
            sliceDirectionControl.selectedSegment = direction.segmentIndex
        }
        if let currentFunction, let direction {
            let selection: ReviewSliceArm.Selection = walkthroughIndex == nil
                ? .current
                : .paused(graphView.selectedStableID)
            sliceArm = ReviewSliceArm(
                functionID: currentFunction.id,
                entityID: currentFunction.entityChange.entityID,
                direction: direction,
                selection: selection
            )
        } else {
            sliceArm = nil
        }
        updateSliceFocus()
    }

    func pauseSliceForWalkthrough() {
        guard armedSliceDirection != nil, case .current? = sliceArm?.selection else { return }
        sliceArm?.selection = .paused(presentation == .delta ? graphView.selectedStableID : nil)
    }

    func recordPausedSliceSelection(_ stableID: String) {
        guard walkthroughIndex != nil, armedSliceDirection != nil else { return }
        sliceArm?.selection = .paused(stableID)
    }

    func reportUserPreference(_ preference: FlowReviewPreferenceChange) {
        guard reportingSuspensionDepth == 0 else { return }
        reportStateChange(.user)
        delegate?.flowDeltaReviewView(self, didChoose: preference)
    }

    /// Runs a host-requested change and reports it once, as `.host`, however many internal updates it causes.
    func performHostChange(_ change: () -> Void) {
        withoutReportingChanges(change)
        reportStateChange(.host)
    }

    /// Runs internal updates without reporting them, so the caller reports the finished change once.
    func withoutReportingChanges(_ change: () -> Void) {
        reportingSuspensionDepth += 1
        defer { reportingSuspensionDepth -= 1 }
        change()
    }

    /// Tells the delegate about a new state, then about a change in coverage availability. Changes made while
    /// reporting is suspended are reported by the caller, once the view has finished them.
    func reportStateChange(_ cause: FlowReviewChangeCause) {
        guard reportingSuspensionDepth == 0 else { return }
        let state = state
        if state != lastReportedState {
            lastReportedState = state
            Self.logger.debug(
                "Review state changed by \(cause == .user ? "user" : "host", privacy: .public): presentation \(state.presentation.rawValue), slice \(state.slice?.rawValue ?? -1), noise \(state.noise.rawValue, privacy: .public), grouped \(state.groupsByConcern), step \(state.walkthroughStep ?? -1)"
            )
            delegate?.flowDeltaReviewView(self, didChange: state, cause: cause)
        }
        reportCoverageAvailability()
    }

    /// Tells the delegate when `hasCoverage` differs from what it last heard. Only `display(_:)` and
    /// `setCoverage(_:)` change it, and both report through `performHostChange(_:)`, so the delegate hears of it
    /// after the state callback, from a view whose controls and overlays are up to date.
    ///
    /// Only net changes are reported: a `setCoverage(_:)` from the state callback reports for itself, before this
    /// runs for the change that made the callback, so coverage the callback restores reaches the delegate as no
    /// change.
    private func reportCoverageAvailability() {
        let hasCoverage = hasCoverage
        guard hasCoverage != lastReportedCoverageAvailability else { return }
        lastReportedCoverageAvailability = hasCoverage
        Self.logger.debug("Review coverage is now \(hasCoverage ? "available" : "unavailable", privacy: .public)")
        delegate?.flowDeltaReviewView(self, didChangeCoverageAvailability: hasCoverage)
    }
}
