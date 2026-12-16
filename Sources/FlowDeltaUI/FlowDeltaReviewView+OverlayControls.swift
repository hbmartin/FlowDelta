import AppKit
import FlowDeltaCore

/// The graph pane's bar: the overlay controls leading and Fit trailing. Collapse Unchanged and Coverage toggle their
/// overlays on Delta; Paths highlights one of the displayed function's changed paths.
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
        stack.setViews(configureZoomButtons() + [configureFitButton()], in: .trailing)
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
        pathsPopUp.controlSize = .small
        pathsPopUp.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        pathsPopUp.toolTip = Self.pathsToolTip
        pathsPopUp.setAccessibilityLabel("Paths")
        pathsPopUp.autoenablesItems = false
        pathsPopUp.target = self
        pathsPopUp.action = #selector(pathsPopUpChanged(_:))
        sourceView.marksProvider = { [weak self] snapshot in self?.sourceMarks(for: snapshot) }
        reloadPathsMenu()
        updateOverlayControls()
        configureOverlayControlWidths()
        return [collapseUnchangedButton, pathsPopUp, coverageButton]
    }

    private static let pathsToolTip = "Highlight one changed execution path through the function"
    private static let coverageToolTip = "Mark changed nodes that no test runs, when the review has coverage"
    /// The Paths pop-up's width while the graph bar has room for it, whatever path it shows.
    static let pathsPopUpWidth: CGFloat = 160

    /// The overlay controls change their titles without moving the panes. The Paths pop-up keeps one width and cuts
    /// its title in the middle. While the graph pane is too narrow for the bar, the pop-up and then the Coverage
    /// toggle give up width, below the panes' holding priorities, so the dividers stay. They keep the width of their
    /// titles without a path or coverage, "Paths" and "Coverage", and only then move a divider.
    ///
    /// The Coverage toggle cuts its title in the middle too: its untested count leads and its unknown count ends it,
    /// so a cut at the end would hide the unknown changes and let none untested read as all tested. Its tooltip and
    /// accessibility help spell both counts out.
    private func configureOverlayControlWidths() {
        let holding = PaneWidthPriority.yielding.rawValue
        (pathsPopUp.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        (coverageButton.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingMiddle
        let width = pathsPopUp.widthAnchor.constraint(equalToConstant: Self.pathsPopUpWidth)
        width.priority = NSLayoutConstraint.Priority(holding - 4)
        let least = [
            pathsPopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: pathsPopUp.intrinsicContentSize.width),
            coverageButton.widthAnchor.constraint(
                greaterThanOrEqualToConstant: coverageButton.intrinsicContentSize.width
            )
        ]
        least.forEach { $0.priority = .defaultHigh }
        NSLayoutConstraint.activate(least + [
            width,
            pathsPopUp.widthAnchor.constraint(lessThanOrEqualToConstant: Self.pathsPopUpWidth)
        ])
        pathsPopUp.setContentHuggingPriority(NSLayoutConstraint.Priority(holding - 10), for: .horizontal)
        pathsPopUp.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(holding - 10), for: .horizontal)
        coverageButton.setContentCompressionResistancePriority(
            NSLayoutConstraint.Priority(holding - 2),
            for: .horizontal
        )
    }

    /// The Paths pop-up's tooltip and accessibility value name its chosen path in full, because its title is cut to
    /// the pop-up's width.
    func describeChosenPath() {
        let id = pathsPopUp.selectedItem?.representedObject as? String
        if let change = id.flatMap({ id in currentPathDelta?.paths.first { $0.id.rawValue == id } }) {
            pathsPopUp.toolTip = "\(ReviewPathText.name(of: change.kind)): \(ReviewPathText.route(of: change))"
            pathsPopUp.setAccessibilityValue(ReviewPathText.fullTitle(for: change))
        } else {
            pathsPopUp.toolTip = currentPathDelta?.paths.isEmpty == false || overlays.paths == nil
                ? Self.pathsToolTip
                : "No execution path through this function changed"
            pathsPopUp.setAccessibilityValue(pathsPopUp.titleOfSelectedItem)
        }
    }

    /// Fills the Paths pop-up with the displayed function's changed paths, after a "Paths" item that highlights none.
    /// Without paths it holds only that item and is disabled. The first item records what the list was made for.
    func reloadPathsMenu() {
        defer { describeChosenPath() }
        pathsPopUp.removeAllItems()
        let menu = pathsPopUp.menu ?? NSMenu()
        let none = NSMenuItem(title: "Paths", action: nil, keyEquivalent: "")
        none.representedObject = currentPathsMenuKey
        menu.addItem(none)
        guard let delta = currentPathDelta, !delta.paths.isEmpty else {
            pathsPopUp.isEnabled = false
            return
        }
        none.toolTip = "Highlight no path"
        menu.addItem(.separator())
        for change in delta.paths {
            let item = NSMenuItem(title: ReviewPathText.title(for: change), action: nil, keyEquivalent: "")
            item.representedObject = change.id.rawValue
            let description = "\(ReviewPathText.name(of: change.kind)): \(ReviewPathText.route(of: change))"
            item.toolTip = description
            item.setAccessibilityLabel(description)
            menu.addItem(item)
        }
        if delta.paths.count < delta.changeCounts.total {
            let more = NSMenuItem(
                title: "\(delta.paths.count) of \(delta.changeCounts.total) changed paths shown",
                action: nil,
                keyEquivalent: ""
            )
            more.isEnabled = false
            menu.addItem(.separator())
            menu.addItem(more)
        }
        pathsPopUp.isEnabled = true
    }

    /// Brings the overlay controls up to date with `overlays`. Coverage keeps a saved choice while it is unavailable,
    /// and counts the report's untested changes when it is available, in its title and, in full, on its tooltip's
    /// second line.
    func updateOverlayControls() {
        collapseUnchangedButton.state = overlays.collapsesUnchanged ? .on : .off
        coverageButton.state = overlays.showsCoverage ? .on : .off
        coverageButton.isEnabled = displayedCoverage != nil
        coverageButton.title = coverageButtonTitle
        let summary = coverageSummary
        coverageButton.toolTip = summary.map { "\(Self.coverageToolTip)\n\($0)" } ?? Self.coverageToolTip
        coverageButton.setAccessibilityHelp(summary)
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
        sourceView.reloadMarks()
    }

    /// Draws Delta again with the current overlays, keeping the selection, the slice and the walkthrough's emphasis.
    /// Other presentations pick the overlays up when they return to Delta.
    func redrawDeltaOverlays() {
        guard presentation == .delta, currentFunction != nil else { return }
        renderCurrentMode(
            animated: !reducesMotion,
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
