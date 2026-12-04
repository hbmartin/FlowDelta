import AppKit
import FlowDeltaCore
import Foundation
import HighlightKit

/// A source pane: a title above the highlighted text of one side of a file, with a change gutter beside it.
///
/// The text view uses TextKit 1 (`NSLayoutManager`), whose line fragments place the gutter's marks.
@MainActor
@objc(FDFlowSourceView)
public final class FlowSourceView: NSView {
    private let titleLabel = NSTextField(labelWithString: "Source")
    private let scrollView = FlowSourceScrollView()
    /// The text, laid out with TextKit 1.
    public let textView = NSTextView(usingTextLayoutManager: false)
    /// The change gutter beside the text.
    let gutterView = FlowSourceGutterView()
    private var snapshot: SourceSnapshot?

    /// The font of text the highlighter could not color, made once: the 12-point monospaced system font, or when the
    /// system cannot make it, the user's fixed-pitch font, then the system font.
    static let plainTextFont = NSFont.monospacedSystemFontIfAvailable(ofSize: 12, weight: .regular)
        ?? NSFont.userFixedPitchFont(ofSize: 12)
        ?? .systemFont(ofSize: 12)

    /// Supplies the gutter's marks for each snapshot the pane displays; nil, or nil marks, leave the gutter empty.
    public var marksProvider: ((SourceSnapshot) -> FlowSourceMarks?)? {
        didSet { reloadMarks() }
    }

    /// The marks the gutter draws for the displayed snapshot.
    public var displayedMarks: FlowSourceMarks? {
        gutterView.marks
    }

    /// Asks `marksProvider` again for the displayed snapshot's marks, after what they are made from changed. The
    /// gutter is left alone when they did not change.
    public func reloadMarks() {
        let marks = snapshot.flatMap { marksProvider?($0) }
        if marks != gutterView.marks {
            gutterView.marks = marks
        }
    }

    /// The marks made last and what they were made from.
    private var madeMarks: (inputs: AnyHashable, marks: FlowSourceMarks?)?
    /// How many times `marks(for:make:)` made marks rather than reusing them.
    private(set) var marksMadeCount = 0

    /// The marks made from `inputs`: those made last when their inputs were equal, otherwise `make()`'s.
    func marks(for inputs: AnyHashable, make: () -> FlowSourceMarks?) -> FlowSourceMarks? {
        if let madeMarks, madeMarks.inputs == inputs {
            return madeMarks.marks
        }
        let marks = make()
        marksMadeCount += 1
        madeMarks = (inputs, marks)
        return marks
    }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureView()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    public func display(_ snapshot: SourceSnapshot?, title: String) {
        self.snapshot = snapshot
        titleLabel.stringValue = title
        guard let snapshot else {
            textView.string = "Source unavailable"
            gutterView.textDidChange()
            reloadMarks()
            return
        }
        let highlighted = try? Highlighter.shared.attributedString(
            for: snapshot.text,
            selection: .named(snapshot.language.rawValue),
            theme: .xcode
        )
        textView.textStorage?.setAttributedString(
            highlighted ?? NSAttributedString(string: snapshot.text, attributes: [.font: Self.plainTextFont])
        )
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        gutterView.textDidChange()
        reloadMarks()
    }

    public var displayedPath: String? {
        snapshot?.path
    }

    public var displayedTitle: String {
        titleLabel.stringValue
    }

    public func select(_ range: SourceRange?) {
        if highlight(range) {
            window?.makeFirstResponder(textView)
        }
    }

    @discardableResult
    func highlight(_ range: SourceRange?) -> Bool {
        guard let range, let snapshot else { return false }
        let maximum = snapshot.text.utf16.count
        let location = min(maximum, max(0, range.start.utf16Offset))
        let length = min(maximum - location, max(0, range.end.utf16Offset - location))
        let selection = NSRange(location: location, length: length)
        textView.setSelectedRange(selection)
        textView.scrollRangeToVisible(selection)
        return true
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override public func layout() {
        super.layout()
        gutterView.refreshVisibleAccessibilityFrames()
    }

    /// Layer colors are resolved once, so they are resolved for this view's appearance rather than the app's.
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = FlowPalette.resolved(for: effectiveAppearance).sourceHeader.cgColor
        }
    }

    private func configureView() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        updateColors()

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        addSubview(scrollView)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scrollView.documentView = textView
        gutterView.scrollView = scrollView
        gutterView.clientView = textView
        scrollView.verticalRulerView = gutterView
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            scrollView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 5),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @objc private func clipViewBoundsDidChange(_: Notification) {
        gutterView.clientViewDidScroll()
    }
}

/// The source pane's scroll view. Its gutter floats over the clip view, which makes room for it with a leading inset
/// that tiling adds only after the text view has sized itself; so after tiling it refits the text view, and when the
/// leading inset changes it shows the text from its leading edge.
@MainActor
private final class FlowSourceScrollView: NSScrollView {
    override func tile() {
        let inset = contentView.contentInsets.left
        super.tile()
        (documentView as? NSTextView)?.sizeToFit()
        guard contentView.contentInsets.left != inset else { return }
        contentView.scroll(to: NSPoint(x: -contentView.contentInsets.left, y: contentView.bounds.minY))
        reflectScrolledClipView(contentView)
    }
}
