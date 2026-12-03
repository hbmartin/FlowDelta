import AppKit
import FlowDeltaCore

/// The magnifications a graph pane steps through, and the magnification at which a graph fits a pane.
enum GraphZoom {
    enum Direction {
        case zoomIn
        case zoomOut
    }

    static let minimum: CGFloat = 0.25
    static let maximum: CGFloat = 2
    /// The magnifications ⌘+ and ⌘− step through. Actual size is one of them, so stepping always returns to it.
    static let steps: [CGFloat] = [0.25, 0.33, 0.5, 0.67, 0.75, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2]
    /// How far apart two magnifications must be to count as different steps.
    private static let tolerance: CGFloat = 0.005

    static func clamped(_ magnification: CGFloat) -> CGFloat {
        min(maximum, max(minimum, magnification))
    }

    /// The next step from `magnification` in `direction`, stopping at the ends of the range.
    static func step(_ direction: Direction, from magnification: CGFloat) -> CGFloat {
        switch direction {
        case .zoomIn:
            steps.first { $0 > magnification + tolerance } ?? maximum
        case .zoomOut:
            steps.last { $0 < magnification - tolerance } ?? minimum
        }
    }

    /// The magnification at which `content` fits inside `visible`, up to `upperBound`, or nil while
    /// either has no area.
    static func fit(_ content: CGSize, in visible: CGSize, upTo upperBound: CGFloat = maximum) -> CGFloat? {
        guard content.width > 0, content.height > 0, visible.width > 0, visible.height > 0 else { return nil }
        let scale = min(visible.width / content.width, visible.height / content.height)
        guard scale > 0, scale.isFinite else { return nil }
        return min(upperBound, maximum, scale)
    }
}

/// A graph pane's scroll view. It magnifies within `GraphZoom`'s range, keeps its scrollers up, and while Fit is on it
/// refits whenever the pane or the graph changes size, until the reviewer zooms.
@MainActor
final class ReviewGraphScrollView: NSScrollView {
    /// Called when the scroll view joins or leaves a pane.
    var onSuperviewChange: (() -> Void)?
    /// The largest magnification Fit may choose while Fit is on, or nil when the reviewer's zoom holds.
    private(set) var fitLimit: CGFloat?
    private var isFitting = false

    func configure(document: NSView) {
        hasVerticalScroller = true
        hasHorizontalScroller = true
        // Legacy-style scrollers stay up; overlay-style ones follow the system's "Show scroll bars" setting.
        autohidesScrollers = false
        borderType = .noBorder
        allowsMagnification = true
        minMagnification = GraphZoom.minimum
        maxMagnification = GraphZoom.maximum
        documentView = document
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(documentFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: document
        )
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        onSuperviewChange?()
    }

    override func tile() {
        super.tile()
        refit()
    }

    override func magnify(with event: NSEvent) {
        guard fitLimit == nil || magnification >= GraphZoom.minimum || event.magnification > 0 else { return }
        fitLimit = nil
        minMagnification = GraphZoom.minimum
        super.magnify(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        fitLimit = nil
        minMagnification = GraphZoom.minimum
        super.smartMagnify(with: event)
    }

    @objc private func documentFrameDidChange(_: Notification) {
        refit()
    }

    /// Fits the whole graph into the pane, up to `upperBound`, and keeps it fitted until the reviewer zooms.
    func fitDocument(upTo upperBound: CGFloat = GraphZoom.maximum) {
        fitLimit = upperBound
        refit()
    }

    /// Ends Fit and magnifies around the middle of the visible graph.
    func zoom(to magnification: CGFloat) {
        fitLimit = nil
        let visible = documentVisibleRect
        minMagnification = GraphZoom.minimum
        setMagnification(GraphZoom.clamped(magnification), centeredAt: CGPoint(x: visible.midX, y: visible.midY))
    }

    /// Restores a zoom saved with `fitLimit` and `magnification`.
    func restoreZoom(magnification: CGFloat, fitLimit: CGFloat?) {
        if let fitLimit {
            fitDocument(upTo: fitLimit)
        } else {
            zoom(to: magnification)
        }
    }

    private func refit() {
        guard let fitLimit, !isFitting, let document = documentView else { return }
        let visible = Self.contentSize(
            forFrameSize: frame.size,
            horizontalScrollerClass: hasHorizontalScroller ? NSScroller.self : nil,
            verticalScrollerClass: hasVerticalScroller ? NSScroller.self : nil,
            borderType: borderType,
            controlSize: .regular,
            scrollerStyle: scrollerStyle
        )
        guard let fit = GraphZoom.fit(document.frame.size, in: visible, upTo: fitLimit) else { return }
        isFitting = true
        defer { isFitting = false }
        minMagnification = min(GraphZoom.minimum, fit)
        magnification = fit
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }
}

/// Zoom: the host API, the Fit button and ⌘+, ⌘− and ⌘0. Zooming acts on every graph pane on screen.
public extension FlowDeltaReviewView {
    /// How large the graph is drawn, where 1 is actual size. In Before / After, the base graph's magnification.
    var graphMagnification: CGFloat {
        graphScrollView.magnification
    }

    /// Zooms the graphs in one step, up to twice actual size.
    func zoomIn() {
        for scrollView in visibleGraphScrollViews {
            scrollView.zoom(to: GraphZoom.step(.zoomIn, from: scrollView.magnification))
        }
    }

    /// Zooms the graphs out one step, down to a quarter of actual size.
    func zoomOut() {
        for scrollView in visibleGraphScrollViews where scrollView.magnification >= GraphZoom.minimum {
            scrollView.zoom(to: GraphZoom.step(.zoomOut, from: scrollView.magnification))
        }
    }

    func zoomToActualSize() {
        for scrollView in visibleGraphScrollViews {
            scrollView.zoom(to: 1)
        }
    }

    /// Fits each whole graph into its pane, between a quarter and twice actual size. The graphs stay fitted as the
    /// panes resize until the reviewer zooms.
    func zoomToFit() {
        for scrollView in visibleGraphScrollViews {
            scrollView.fitDocument()
        }
    }
}

extension FlowDeltaReviewView {
    var visibleGraphScrollViews: [ReviewGraphScrollView] {
        comparisonGraphIsVisible ? [graphScrollView, comparisonGraphScrollView] : [graphScrollView]
    }

    /// The Fit button for the graph pane's bar.
    func configureFitButton() -> NSButton {
        ReviewViewComponents.configureBarButton(fitButton, target: self, action: #selector(fitButtonPressed(_:)))
        fitButton.toolTip = "Fit the whole graph in the pane. ⌘+ zooms in, ⌘− zooms out and ⌘0 shows actual size."
        fitButton.setAccessibilityLabel("Fit Graph")
        return fitButton
    }

    @objc func fitButtonPressed(_: NSButton) {
        zoomToFit()
    }

    /// The Zoom Out and Zoom In buttons for the graph pane's bar, before Fit.
    func configureZoomButtons() -> [NSButton] {
        let buttons = [
            (zoomOutButton, #selector(zoomOutPressed(_:)), "minus.magnifyingglass", "Zoom Out", "⌘−"),
            (zoomInButton, #selector(zoomInPressed(_:)), "plus.magnifyingglass", "Zoom In", "⌘+")
        ]
        for (button, action, symbol, label, shortcut) in buttons {
            ReviewViewComponents.configureBarButton(button, target: self, action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel(label)
            button.toolTip = "\(label) one step (\(shortcut)). ⌘0 shows actual size."
        }
        return buttons.map(\.0)
    }

    @objc func zoomOutPressed(_: NSButton) {
        zoomOut()
    }

    @objc func zoomInPressed(_: NSButton) {
        zoomIn()
    }

    /// Before / After fits both graphs, never above actual size, and Delta gets back the zoom it had.
    func comparisonPaneDidMove() {
        if comparisonGraphIsVisible {
            comparisonPaneNeedsEvenSplit = true
            deltaZoom = (graphScrollView.magnification, graphScrollView.fitLimit)
            for scrollView in visibleGraphScrollViews {
                scrollView.fitDocument(upTo: 1)
            }
        } else {
            comparisonPaneNeedsEvenSplit = false
            if let deltaZoom {
                graphScrollView.restoreZoom(magnification: deltaZoom.magnification, fitLimit: deltaZoom.fitLimit)
            }
            deltaZoom = nil
        }
    }

    /// ⌘= or ⌘+ zooms in, ⌘− zooms out and ⌘0 shows actual size, while focus is inside the review.
    func performZoomKeyEquivalent(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.shift, .numericPad])
        guard modifiers == .command,
              let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self)
        else { return false }
        switch event.charactersIgnoringModifiers {
        case "=", "+":
            zoomIn()
        case "-":
            zoomOut()
        case "0":
            zoomToActualSize()
        default:
            return false
        }
        return true
    }
}
