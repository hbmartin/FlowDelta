import AppKit
import FlowDeltaCore
import OSLog

/// Keyboard review: Return expands a selected summary or shows the selected node's source, Space toggles its slice,
/// Escape clears the slice. Arrows, Home and End move between nodes inside FlowGraphView.
extension FlowDeltaReviewView {
    public func flowGraphView(_ view: FlowGraphView, perform command: FlowGraphKeyCommand) -> Bool {
        Self.logger.debug("Graph key command \(command.rawValue)")
        switch command {
        case .activate:
            guard let stableID = view.selectedStableID else { return false }
            if view === graphView, expandSummary(withStableID: stableID) {
                return true
            }
            flowGraphView(view, didSelectNodeWithStableID: stableID)
            window?.makeFirstResponder(sourceView.textView)
            reportStateChange(.user)
        case .toggleSlice:
            guard view === graphView, sliceControlsAvailable, view.selectedStableID != nil else { return false }
            applySlice(armedSliceDirection == nil ? preferredSliceDirection : nil)
            reportUserPreference(.slice(armedSliceDirection))
        case .cancel:
            guard sliceControlsAvailable, armedSliceDirection != nil else { return false }
            applySlice(nil)
            reportUserPreference(.slice(nil))
        }
        return true
    }

    /// Zoom shortcuts come first, so ⌘+, ⌘− and ⌘0 zoom the graph wherever focus is inside the review. ⌘I explains
    /// the focused graph's selection.
    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        performZoomKeyEquivalent(event) || performExplainKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

    /// Stable identifiers hosts and UI tests can query; see README "Embedding".
    func assignAccessibilityIdentifiers() {
        let identified: [(NSView, String)] = [
            (self, "FlowDelta.Review"),
            (revisionLabel, "FlowDelta.Review.Revisions"),
            (summaryLabel, "FlowDelta.Review.Summary"),
            (tableView, "FlowDelta.Review.Triage"),
            (functionLabel, "FlowDelta.Review.Function"),
            (modeControl, "FlowDelta.Review.Presentation"),
            (sliceButton, "FlowDelta.Review.Slice"),
            (sliceDirectionControl, "FlowDelta.Review.SliceDirection"),
            (graphView, "FlowDelta.Review.Graph"),
            (comparisonGraphView, "FlowDelta.Review.ComparisonGraph"),
            (sourceView.textView, "FlowDelta.Review.Source"),
            (noisePopUp, "FlowDelta.Review.Noise"),
            (groupCheckbox, "FlowDelta.Review.GroupByConcern"),
            (hiddenNoiseButton, "FlowDelta.Review.HiddenNoise"),
            (walkthroughButton, "FlowDelta.Review.Walkthrough"),
            (tangledBanner, "FlowDelta.Review.TangledBanner"),
            (tangledBanner.messageLabel, "FlowDelta.Review.TangledBanner.Message"),
            (tangledGroupButton, "FlowDelta.Review.TangledBanner.Group"),
            (walkthroughBar, "FlowDelta.Review.WalkthroughBar"),
            (walkthroughPreviousButton, "FlowDelta.Review.Walkthrough.Previous"),
            (walkthroughNextButton, "FlowDelta.Review.Walkthrough.Next"),
            (walkthroughStepLabel, "FlowDelta.Review.Walkthrough.Step"),
            (walkthroughBar.messageLabel, "FlowDelta.Review.Walkthrough.Narration"),
            (walkthroughDoneButton, "FlowDelta.Review.Walkthrough.Done"),
            (fitButton, "FlowDelta.Review.Fit"),
            (zoomOutButton, "FlowDelta.Review.ZoomOut"),
            (zoomInButton, "FlowDelta.Review.ZoomIn"),
            (collapseUnchangedButton, "FlowDelta.Review.CollapseUnchanged"),
            (pathsPopUp, "FlowDelta.Review.Paths"),
            (coverageButton, "FlowDelta.Review.Coverage")
        ]
        for (view, identifier) in identified {
            view.setAccessibilityIdentifier(identifier)
        }
        noisePopUp.setAccessibilityLabel("Noise")
        tangledBanner.setAccessibilityRole(.group)
        walkthroughBar.setAccessibilityRole(.group)
        walkthroughBar.setAccessibilityLabel("Walkthrough")
        graphView.setAccessibilityLabel("Flow graph")
        comparisonGraphView.setAccessibilityLabel("Target flow graph")
        // Configured here because this runs once, as the view is built.
        configureSummaryExpansion()
    }

    /// Tab moves through the review in visual order: the header controls, the tangled and walkthrough bars, the
    /// triage list, the detail header, the graph bar, the graphs on screen and the source, then on to the host's
    /// controls or back to the header in a standalone review.
    /// AppKit skips hidden and disabled controls, and buttons unless Full Keyboard Access is on, so every control
    /// stays in the loop.
    func configureKeyViewLoop() {
        let views: [NSView] = [
            hiddenNoiseButton, noisePopUp, groupCheckbox, walkthroughButton,
            tangledGroupButton, walkthroughPreviousButton, walkthroughNextButton, walkthroughDoneButton,
            tableView,
            modeControl, sliceButton, sliceDirectionControl,
            collapseUnchangedButton, pathsPopUp, coverageButton, zoomOutButton, zoomInButton, fitButton,
            graphView
        ]
        let source = sourceView.textView
        let allViews = views + [comparisonGraphView, source]
        func outside(_ view: NSView) -> Bool {
            guard let host = window?.contentView, host !== self, isDescendant(of: host) else { return false }
            return view !== host && view.isDescendant(of: host) && !view.isDescendant(of: self)
        }
        let incoming = allViews.lazy.compactMap(\.previousKeyView).first(where: outside)
        let outgoing = allViews.reversed().lazy.compactMap(\.nextKeyView).first(where: outside)
        for (view, next) in zip(views, views.dropFirst()) {
            view.nextKeyView = next
        }
        graphView.nextKeyView = comparisonGraphIsVisible ? comparisonGraphView : source
        comparisonGraphView.nextKeyView = comparisonGraphIsVisible ? source : nil
        source.nextKeyView = outgoing ?? incoming ?? hiddenNoiseButton
        incoming?.nextKeyView = hiddenNoiseButton
    }
}

public extension FlowDeltaReviewView {
    /// A window first shown without an initial first responder replaces every key view loop in it with one of its
    /// own. Starting in the triage list keeps the review's loop; a host that names its own first responder keeps it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, window.contentView === self, window.initialFirstResponder == nil {
            window.initialFirstResponder = tableView
        }
    }
}
