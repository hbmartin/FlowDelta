import AppKit
import FlowDeltaCore

/// The graph pane's bar: the overlay controls leading and Fit trailing. Collapse Unchanged and Coverage toggle their
/// overlays on Delta; Paths waits for the paths overlay to fill it.
extension FlowDeltaReviewView {
    func configureGraphBar() -> NSView {
        let bar = ReviewChromeView()
        bar.drawsBottomSeparator = true
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setViews(configureOverlayControls(), in: .leading)
        stack.setViews([configureFitButton()], in: .trailing)
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 28),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    func configureOverlayControls() -> [NSView] {
        for (button, action) in [
            (collapseUnchangedButton, #selector(collapseUnchangedChanged(_:))),
            (coverageButton, #selector(coverageChanged(_:)))
        ] {
            button.controlSize = .small
            button.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            button.target = self
            button.action = action
        }
        collapseUnchangedButton.toolTip = "Collapse the regions of the Delta graph that did not change into summaries"
        coverageButton.toolTip = "Mark changed nodes that no test runs, when the review has coverage"
        pathsPopUp.controlSize = .small
        pathsPopUp.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        pathsPopUp.toolTip = "Highlight one changed execution path through the function"
        pathsPopUp.setAccessibilityLabel("Paths")
        reloadPathsMenu()
        updateOverlayControls()
        return [collapseUnchangedButton, pathsPopUp, coverageButton]
    }

    /// Fills the Paths pop-up for the displayed function. Until the paths overlay lists paths here, it holds a
    /// disabled placeholder.
    func reloadPathsMenu() {
        pathsPopUp.removeAllItems()
        pathsPopUp.addItem(withTitle: "Paths")
        pathsPopUp.isEnabled = false
    }

    /// Brings the overlay controls up to date with `overlays`. Coverage keeps a saved choice while it is unavailable.
    func updateOverlayControls() {
        collapseUnchangedButton.state = overlays.collapsesUnchanged ? .on : .off
        coverageButton.state = overlays.showsCoverage ? .on : .off
        coverageButton.isEnabled = overlays.coverage != nil
        configureKeyViewLoop()
    }

    @objc func collapseUnchangedChanged(_ sender: NSButton) {
        withoutReportingChanges { applyCollapsesUnchanged(sender.state == .on) }
        reportUserPreference(.collapseUnchanged(overlays.collapsesUnchanged))
    }

    @objc func coverageChanged(_ sender: NSButton) {
        withoutReportingChanges { applyShowsCoverage(sender.state == .on) }
        reportUserPreference(.showCoverage(overlays.showsCoverage))
    }

    func applyCollapsesUnchanged(_ collapses: Bool) {
        guard collapses != overlays.collapsesUnchanged else { return updateOverlayControls() }
        overlays.collapsesUnchanged = collapses
        updateOverlayControls()
        redrawDeltaOverlays()
    }

    func applyShowsCoverage(_ shows: Bool) {
        guard shows != overlays.showsCoverage else { return updateOverlayControls() }
        overlays.showsCoverage = shows
        updateOverlayControls()
        redrawDeltaOverlays()
    }

    /// Draws Delta again with the current overlays, keeping the selection, the slice and the walkthrough's emphasis.
    /// Other presentations pick the overlays up when they return to Delta.
    func redrawDeltaOverlays() {
        guard presentation == .delta, currentFunction != nil else { return }
        renderCurrentMode(
            animated: !ReviewViewComponents.prefersReducedMotion,
            restoring: graphView.selectedStableID
        )
    }
}

/// Review chrome drawn in system colors, so it follows the review's appearance: the window background, with an
/// optional separator along its bottom edge.
@MainActor
final class ReviewChromeView: NSView {
    var drawsBottomSeparator = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        translatesAutoresizingMaskIntoConstraints = false
    }

    override var isOpaque: Bool {
        true
    }

    override func draw(_: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        guard drawsBottomSeparator else { return }
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.minX, y: isFlipped ? bounds.maxY - 1 : bounds.minY, width: bounds.width, height: 1).fill()
    }
}
