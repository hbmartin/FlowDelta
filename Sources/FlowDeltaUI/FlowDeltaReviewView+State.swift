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

/// The typed host API: the review's observable state, its setters and change reporting.
public extension FlowDeltaReviewView {
    var presentation: FlowReviewPresentation {
        FlowReviewPresentation(rawValue: modeControl.selectedSegment) ?? .delta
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
            selectedNodeStableID: graphView.selectedStableID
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
            modeControl.selectedSegment = presentation.rawValue
            renderCurrentMode(animated: false)
        }
    }

    /// Arms a slice in `direction` for the current function, or clears it with nil. Only Delta draws the slice.
    func setSlice(_ direction: FlowSliceDirection?) {
        performHostChange { applySlice(direction) }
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
        FlowSliceDirection(rawValue: sliceDirectionControl.selectedSegment) ?? .forward
    }

    func applySlice(_ direction: FlowSliceDirection?) {
        if let direction {
            sliceDirectionControl.selectedSegment = direction.rawValue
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

    /// Tells the delegate about a new state. Changes made while reporting is suspended are reported by the caller.
    func reportStateChange(_ cause: FlowReviewChangeCause) {
        guard reportingSuspensionDepth == 0 else { return }
        let state = state
        guard state != lastReportedState else { return }
        lastReportedState = state
        Self.logger.debug(
            "Review state changed by \(cause == .user ? "user" : "host", privacy: .public): presentation \(state.presentation.rawValue), slice \(state.slice?.rawValue ?? -1), noise \(state.noise.rawValue, privacy: .public), grouped \(state.groupsByConcern), step \(state.walkthroughStep ?? -1)"
        )
        delegate?.flowDeltaReviewView(self, didChange: state, cause: cause)
    }
}
