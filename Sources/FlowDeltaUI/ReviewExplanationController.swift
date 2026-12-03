import AppKit
import FlowDeltaCore

/// The Explain popover's content: the explanation's lines top to bottom, as `flowdelta explain` prints them but
/// indented instead of drawn with connectors. A line that names a node of the function is a button selecting that
/// node; every other line is selectable text. Copy copies the whole explanation as text, and Escape closes it.
@MainActor
final class ReviewExplanationController: NSViewController, NSTextFieldDelegate, NSPopoverDelegate {
    /// One line of the explanation, `depth` levels under the header.
    struct Line: Hashable {
        let depth: Int
        let text: String
        /// The node delta the line names, when it names a node of the function.
        let nodeID: StableID?
    }

    static let width: CGFloat = 520
    static let maximumHeight: CGFloat = 480
    private static let indent: CGFloat = 14
    private static let inset: CGFloat = 12

    let explanation: FlowExplanation
    let lines: [Line]
    /// Each line's view, in line order: a button for a line naming a node, otherwise a selectable label.
    private(set) var lineViews: [NSView] = []
    let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    /// Selects a node the explanation names.
    var onSelectNode: (StableID) -> Void = { _ in }
    /// Copies the explanation's text.
    var onCopy: (String) -> Void = { _ in }
    /// Closes the popover and returns focus to the graph.
    var onClose: () -> Void = {}
    /// Tells the review AppKit closed the popover, as a click outside it does.
    var onDidClose: () -> Void = {}

    init(explanation: FlowExplanation) {
        self.explanation = explanation
        lines = Self.lines(for: explanation)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// The header naming the node, revisions and noise policy, then the outline's branches, depth first.
    static func lines(for explanation: FlowExplanation) -> [Line] {
        func flatten(_ branches: [FlowExplanationOutline.Branch], depth: Int) -> [Line] {
            branches.flatMap { branch in
                let text = TerminalText.escapingControlCharacters(FlowExplanationOutline.line(branch, markdown: false))
                return [Line(depth: depth, text: text, nodeID: branch.nodeID)]
                    + flatten(branch.children, depth: depth + 1)
            }
        }
        let header = TerminalText.escapingControlCharacters(FlowExplanationOutline.header(of: explanation))
        return [Line(depth: 0, text: header, nodeID: nil)]
            + flatten(FlowExplanationOutline.branches(for: explanation), depth: 1)
    }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        lineViews = lines.indices.map(makeView(forLine:))
        var rows: [NSView] = []
        for (line, view) in zip(lines, lineViews) {
            // Each line sits in a row as wide as the popover, indented by its depth.
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: row.topAnchor),
                view.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: CGFloat(line.depth) * Self.indent),
                view.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
                row.widthAnchor.constraint(equalToConstant: Self.width - 2 * Self.inset)
            ])
            stack.addArrangedSubview(row)
            rows.append(row)
        }
        configureCopyButton()
        stack.setCustomSpacing(10, after: rows.last ?? stack)
        stack.addArrangedSubview(copyButton)

        let document = ReviewExplanationDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = document
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalToConstant: Self.width)
        ])
        let height = min(stack.fittingSize.height, Self.maximumHeight)
        let content = ReviewExplanationView(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
        content.onCancel = { [weak self] in self?.onClose() }
        content.setAccessibilityElement(true)
        content.setAccessibilityRole(.group)
        content.setAccessibilityLabel(lines.first?.text)
        content.setAccessibilityHelp("Why the node is in the delta. A line naming a node selects it; Escape closes.")
        content.setAccessibilityIdentifier("FlowDelta.Review.Explanation")
        scrollView.frame = content.bounds
        scrollView.autoresizingMask = [.width, .height]
        content.addSubview(scrollView)
        view = content
        preferredContentSize = content.frame.size
    }

    override func cancelOperation(_: Any?) {
        onClose()
    }

    func popoverDidClose(_: Notification) {
        onDidClose()
    }

    /// Escape in a selected line closes the popover too.
    func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        onClose()
        return true
    }

    private func makeView(forLine index: Int) -> NSView {
        let line = lines[index]
        let width = Self.width - 2 * Self.inset - CGFloat(line.depth) * Self.indent
        guard let nodeID = line.nodeID else {
            let label = NSTextField(wrappingLabelWithString: line.text)
            label.isSelectable = true
            label.delegate = self
            label.preferredMaxLayoutWidth = width
            label.font = line.depth == 0 ? .boldSystemFont(ofSize: NSFont.systemFontSize)
                : .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = line.depth == 0 ? .labelColor : .secondaryLabelColor
            return label
        }
        let button = NSButton(title: line.text, target: self, action: #selector(selectNode(_:)))
        button.isBordered = false
        button.alignment = .left
        button.lineBreakMode = .byTruncatingTail
        button.contentTintColor = .linkColor
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.identifier = NSUserInterfaceItemIdentifier("FlowDelta.Review.Explanation.Node.\(nodeID.rawValue)")
        button.toolTip = "Select this node in the graph: \(line.text)"
        // A borderless button reads as unknown unless told it is a button.
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel(line.text)
        button.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        button.tag = index
        return button
    }

    private func configureCopyButton() {
        copyButton.target = self
        copyButton.action = #selector(copyExplanation(_:))
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        copyButton.identifier = NSUserInterfaceItemIdentifier("FlowDelta.Review.Explanation.Copy")
        copyButton.setAccessibilityLabel("Copy Explanation")
        copyButton.toolTip = "Copy the explanation as text, as flowdelta explain prints it"
    }

    @objc private func selectNode(_ sender: NSButton) {
        guard lines.indices.contains(sender.tag), let id = lines[sender.tag].nodeID else { return }
        onSelectNode(id)
    }

    @objc private func copyExplanation(_: NSButton) {
        onCopy(FlowExplanationOutline.text(explanation))
    }
}

/// The popover's content. It takes focus when the popover opens, so Escape reaches it.
@MainActor
final class ReviewExplanationView: NSView {
    var onCancel: () -> Void = {}

    override var acceptsFirstResponder: Bool {
        true
    }

    override func cancelOperation(_: Any?) {
        onCancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\u{1b}" {
            onCancel()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// Lays the explanation out from the top.
@MainActor
private final class ReviewExplanationDocumentView: NSView {
    override var isFlipped: Bool {
        true
    }
}
