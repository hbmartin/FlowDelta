import AppKit
import FlowDeltaCore

typealias ReviewRow = FlowTriageEntry

/// A triage list row: a concern group heading or an entity change.
enum TriageRow {
    case group(title: String, kind: FlowConcernKind?)
    case entity(ReviewRow)

    var entity: ReviewRow? {
        if case let .entity(row) = self {
            row
        } else {
            nil
        }
    }

    /// The heading a group row shows: its title without code quotes, then its kind.
    static func heading(title: String, kind: FlowConcernKind?) -> String {
        let plain = title.replacingOccurrences(of: "`", with: "")
        guard let kind else { return plain }
        return "\(plain) · \(kind.rawValue.capitalized)"
    }
}

extension FlowChangeClassification {
    var reviewLabel: String {
        switch self {
        case .guardInserted: "guard inserted"
        case .conditionChanged: "condition changed"
        case .earlyReturnAdded: "early return added"
        case .branchAdded: "branch added"
        case .branchRemoved: "branch removed"
        case .loopChanged: "loop changed"
        case .errorPathAdded: "error path added"
        }
    }
}

@MainActor
enum ReviewViewComponents {
    static func short(_ revision: String) -> String {
        String(revision.prefix(8))
    }

    /// The triage list's color for a change kind, from the palette in the list's appearance.
    static func color(for kind: EntityChangeKind) -> NSColor {
        guard kind != .unchanged else { return .secondaryLabelColor }
        return FlowPalette.dynamic { $0.text(for: kind) }
    }

    static func makeCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let field = NSTextField(labelWithString: "")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.lineBreakMode = .byTruncatingTail
        cell.textField = field
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    /// A concern group heading, drawn as a source-list section header.
    static func makeGroupCell(heading: String, row: Int) -> NSTableCellView {
        let cell = makeCell(identifier: NSUserInterfaceItemIdentifier("group"))
        cell.textField?.stringValue = heading.uppercased()
        cell.textField?.toolTip = heading
        cell.textField?.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        cell.textField?.textColor = .secondaryLabelColor
        cell.setAccessibilityLabel(heading)
        cell.setAccessibilityIdentifier("FlowDelta.Review.TriageGroup.\(row)")
        return cell
    }

    static var prefersReducedMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// A small control for the review's accessory bars.
    static func configureBarButton(_ button: NSButton, target: AnyObject, action: Selector) {
        button.bezelStyle = .recessed
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        button.target = target
        button.action = action
    }

    /// The delta legend: each changed state's swatch shows its color and its cue.
    static func makeLegend() -> ReviewLegend {
        ReviewLegend(states: [.added, .removed, .modified, .affected])
    }
}

/// The delta legend, beside the function title. The title truncates first, down to its least width, keeping its
/// whole text in its tooltip; only then does the legend give way, by dropping its names and keeping its swatches,
/// which still draw each state's cue and name it in a tooltip. It shows the names again when there is room.
@MainActor
final class ReviewLegend: NSView {
    private static let spacing: CGFloat = 10
    private static let compactSpacing: CGFloat = 6
    /// The color of the state names, at AA contrast on the function header in either appearance.
    static let nameColor = FlowPalette.dynamic(\.secondaryText)
    private let items: [LegendItem]

    init(states: [DeltaState]) {
        items = states.map(LegendItem.init(state:))
        super.init(frame: .zero)
        items.forEach(addSubview)
        setAccessibilityIdentifier("FlowDelta.Review.Legend")
        // The title's text gives way at the title's compression resistance, before the legend's names; its least
        // width outranks both, so the names go once the title is down to it.
        let titlePriority = NSLayoutConstraint.Priority.defaultLow.rawValue
        setContentCompressionResistancePriority(.init(titlePriority + 1), for: .horizontal)
        let swatches = widthAnchor.constraint(greaterThanOrEqualToConstant: compactWidth)
        swatches.priority = .init(titlePriority + 2)
        swatches.isActive = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// Whether the legend shows only its swatches, because it was given less than its natural width.
    var isCompact: Bool {
        bounds.width < fullWidth - 0.5
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: fullWidth, height: items.map(\.height).max() ?? LegendSwatch.size.height)
    }

    override func layout() {
        super.layout()
        let compact = isCompact
        let spacing = compact ? Self.compactSpacing : Self.spacing
        var x = bounds.width - (compact ? compactWidth : fullWidth)
        for item in items {
            item.showsName = !compact
            let width = compact ? LegendSwatch.size.width : item.fullWidth
            item.frame = NSRect(x: x, y: 0, width: width, height: bounds.height)
            x += width + spacing
        }
    }

    private var fullWidth: CGFloat {
        items.map(\.fullWidth).reduce(0, +) + Self.spacing * CGFloat(max(0, items.count - 1))
    }

    private var compactWidth: CGFloat {
        CGFloat(items.count) * LegendSwatch.size.width + Self.compactSpacing * CGFloat(max(0, items.count - 1))
    }
}

@MainActor
final class SnowLeopardHeaderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let palette = FlowPalette.resolved(for: effectiveAppearance)
        NSGradient(colors: palette.headerGradient)?.draw(in: bounds, angle: -90)
        palette.headerRule.setFill()
        NSBezierPath(rect: NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 1)).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A slim bar under the header for a notice or the walkthrough, in the manner of a Snow Leopard info bar.
@MainActor
final class ReviewInfoBar: NSView {
    let messageLabel = NSTextField(labelWithString: "")
    let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    /// Lays out the bar's controls, with the message between the leading and trailing ones.
    func setViews(leading: [NSView], trailing: [NSView]) {
        stack.setViews(leading + [messageLabel], in: .leading)
        stack.setViews(trailing, in: .trailing)
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = FlowPalette.resolved(for: effectiveAppearance)
        NSGradient(colors: palette.infoBarGradient)?.draw(in: bounds, angle: -90)
        palette.infoBarRule.setFill()
        NSBezierPath(rect: NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 1)).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// One legend entry: a small node drawn with a state's color and cue, then the state's name unless the legend is
/// compact.
@MainActor
private final class LegendItem: NSView {
    private static let nameGap: CGFloat = 4
    private let swatch: LegendSwatch
    private let name: NSTextField

    init(state: DeltaState) {
        swatch = LegendSwatch(state: state)
        let title = FlowNodeDecoration.spokenName(of: state)
        name = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        name.font = NSFont.systemFont(ofSize: 10)
        name.textColor = ReviewLegend.nameColor
        name.setAccessibilityElement(false)
        addSubview(swatch)
        addSubview(name)
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        let cues = FlowStateCue(FlowNodeDecoration(state: state)).descriptions
        setAccessibilityLabel(([title] + cues).joined(separator: ", "))
    }

    var showsName = true {
        didSet {
            guard showsName != oldValue else { return }
            name.isHidden = !showsName
        }
    }

    /// The width of the swatch and the name.
    var fullWidth: CGFloat {
        LegendSwatch.size.width + Self.nameGap + ceil(name.intrinsicContentSize.width)
    }

    var height: CGFloat {
        max(LegendSwatch.size.height, ceil(name.intrinsicContentSize.height))
    }

    override func layout() {
        super.layout()
        swatch.frame = NSRect(
            origin: CGPoint(x: 0, y: ((bounds.height - LegendSwatch.size.height) / 2).rounded()),
            size: LegendSwatch.size
        )
        let nameSize = name.intrinsicContentSize
        name.frame = NSRect(
            x: swatch.frame.maxX + Self.nameGap,
            y: ((bounds.height - nameSize.height) / 2).rounded(),
            width: ceil(nameSize.width),
            height: ceil(nameSize.height)
        )
    }

    required init?(coder: NSCoder) {
        nil
    }
}

/// A node in miniature, with its state's fill, outline and cue, drawn in the view's own appearance.
@MainActor
final class LegendSwatch: NSView {
    static let size = CGSize(width: 22, height: 14)
    let state: DeltaState
    /// The appearance the swatch last drew itself in: Aqua or Dark Aqua.
    private(set) var lastDrawnAppearance: NSAppearance.Name?

    init(state: DeltaState) {
        self.state = state
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: NSSize {
        Self.size
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = FlowPalette.resolved(for: effectiveAppearance)
        lastDrawnAppearance = palette.variant == .dark ? .darkAqua : .aqua
        let cue = FlowStateCue(FlowNodeDecoration(state: state))
        let node = bounds.insetBy(dx: 3, dy: 3)
        let shape = NSBezierPath(roundedRect: node, xRadius: 3, yRadius: 3)
        palette.fill(for: state, kind: .basicBlock).setFill()
        shape.fill()
        if cue.isHalfFilled {
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            palette.halfFill(for: state).setFill()
            NSRect(x: node.minX, y: node.minY, width: node.width / 2, height: node.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        palette.stroke(for: state).setStroke()
        if cue.outline == .dashed {
            shape.setLineDash([2, 1.5], count: 2, phase: 0)
        }
        shape.lineWidth = 1
        shape.stroke()
        if cue.hasRing {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
            ring.lineWidth = 1.25
            ring.stroke()
        }
        if let badge = cue.badges.first, let colors = Self.glyphColors(for: state, in: palette) {
            let glyph = NSAttributedString(string: badge.text, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: colors.text
            ])
            let size = glyph.size()
            glyph.draw(at: CGPoint(x: node.midX - size.width / 2, y: node.midY - size.height / 2))
        }
    }

    /// The color of a state's badge glyph in the swatch and the fill it is drawn on, or nil when the state has none.
    static func glyphColors(for state: DeltaState, in palette: FlowPalette) -> (text: NSColor, background: NSColor)? {
        guard !FlowStateCue(FlowNodeDecoration(state: state)).badges.isEmpty else { return nil }
        return (palette.label, palette.fill(for: state, kind: .basicBlock))
    }
}

/// A pop-up button cell that cuts a title too long for it by its `lineBreakMode`, such as in the middle to keep both
/// ends. AppKit cuts a pop-up's title at its tail whatever the cell's line break mode.
final class LineBreakingPopUpButtonCell: NSPopUpButtonCell {
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        guard title.length > 0, title.size().width > frame.width else {
            return super.drawTitle(title, withFrame: frame, in: controlView)
        }
        let cut = NSMutableAttributedString(attributedString: title)
        let style = (title.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?
            .mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        style.lineBreakMode = lineBreakMode
        cut.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: cut.length))
        if !isEnabled {
            cut.addAttribute(.foregroundColor, value: NSColor.disabledControlTextColor, range: NSRange(
                location: 0,
                length: cut.length
            ))
        }
        cut.draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return frame
    }
}
