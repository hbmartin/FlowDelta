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
    static func makeLegend() -> NSStackView {
        let stack = NSStackView(views: [DeltaState.added, .removed, .modified, .affected].map(LegendItem.init(state:)))
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.setAccessibilityIdentifier("FlowDelta.Review.Legend")
        return stack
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

/// One legend entry: a small node drawn with a state's color and cue, then the state's name.
@MainActor
private final class LegendItem: NSView {
    init(state: DeltaState) {
        super.init(frame: .zero)
        let swatch = LegendSwatch(state: state)
        swatch.translatesAutoresizingMaskIntoConstraints = false
        let title = FlowNodeDecoration.spokenName(of: state)
        let label = NSTextField(labelWithString: title)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 10)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityElement(false)
        addSubview(swatch)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        let cues = FlowStateCue(FlowNodeDecoration(state: state)).descriptions
        setAccessibilityLabel(([title] + cues).joined(separator: ", "))
        NSLayoutConstraint.activate([
            swatch.leadingAnchor.constraint(equalTo: leadingAnchor),
            swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: LegendSwatch.size.width),
            swatch.heightAnchor.constraint(equalToConstant: LegendSwatch.size.height),
            label.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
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
        if let badge = cue.badges.first {
            let glyph = NSAttributedString(string: badge.text, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: palette.label
            ])
            let size = glyph.size()
            glyph.draw(at: CGPoint(x: node.midX - size.width / 2, y: node.midY - size.height / 2))
        }
    }
}
