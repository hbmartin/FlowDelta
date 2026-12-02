import AppKit
import FlowDeltaCore

/// The graph pane's bar: the overlay controls leading and Fit trailing.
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
