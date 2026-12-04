import AppKit
import FlowDeltaCore

/// One node of a `FlowGraphView`: its fill, its outline, its state's cue, its label and its selection ring.
///
/// Layers, back to front: a backdrop holding the summary cards and the affected ring, the fill (with its shadow), the
/// half fill, the outline, the label, the selection ring and the badges. Selection only shows its ring, so the
/// state's fill, outline and badges stay visible under it. Joins a builder synthesized are drawn as capsules.
@MainActor
final class FlowNodeView: NSView {
    static let cornerRadius: CGFloat = 9
    static let dashedPattern: [NSNumber] = [6, 4]
    /// Zero-length dashes, which the outline's round caps draw as dots as wide as the line, 4 points apart.
    static let dottedPattern: [NSNumber] = [0, 4]
    private static let ringInset: CGFloat = 5
    private static let selectionInset: CGFloat = 2.5
    private static let stackOffset: CGFloat = 4
    private static let glyphBadgeSize: CGFloat = 18
    private static let textBadgeHeight: CGFloat = 16
    private static let shadowOpacity: Float = 0.16
    /// How far a summary's count sits above the card's bottom edge.
    private static let captionBottomInset: CGFloat = 5
    /// The height a summary card gains to hold its count under its label.
    static let summaryCaptionRoom: CGFloat = 18

    let stableID: StableID
    let rootLayer = CALayer()
    /// The cards stacked behind a summary node.
    let stackLayer = CALayer()
    let ringLayer = CAShapeLayer()
    let fillLayer = CAShapeLayer()
    let halfFillLayer = CAShapeLayer()
    let outlineLayer = CAShapeLayer()
    let labelLayer = CATextLayer()
    let selectionLayer = CAShapeLayer()
    private let badgeContainer = CALayer()
    /// The badges and the summary caption, in drawing order.
    private(set) var badgeLayers: [CALayer] = []
    var onSelect: ((StableID, Bool) -> Void)?
    /// VoiceOver moved its focus to the node, as it does to a rotor's result.
    var onAccessibilityFocus: ((StableID) -> Void)?
    var menuProvider: ((StableID) -> NSMenu?)?
    private let metrics: FlowNodeMetrics
    private var label = ""
    private var isJoin = false

    var isSelected = false {
        didSet { updateSelectionRing() }
    }

    /// Whether the node is outside a highlighted path or slice: drawn in solid colors laid over the canvas, which
    /// still hide the edges under it, with its text at 3:1 contrast on its fill.
    var isDimmed = false {
        didSet {
            guard isDimmed != oldValue, let configuration else { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                configure(
                    node: configuration.node,
                    decoration: configuration.decoration,
                    palette: configuration.palette
                )
            }
        }
    }

    /// What the node last showed, to show it again dimmed or not.
    private var configuration: (node: FlowNode, decoration: FlowNodeDecoration?, palette: FlowPalette)?

    /// Whether the graph's focus ring marks this node, in place of the node's own selection ring.
    var showsFocusRing = false {
        didSet { updateSelectionRing() }
    }

    /// The node's outline in its superview's coordinates, for a focus ring in the node's shape.
    var outlineInSuperview: NSBezierPath {
        NSBezierPath(roundedRect: frame, xRadius: cornerRadius, yRadius: cornerRadius)
    }

    /// The corner radius of the node's outline: a capsule for a synthesized join.
    var cornerRadius: CGFloat {
        isJoin ? bounds.height / 2 : min(Self.cornerRadius, bounds.height / 2)
    }

    /// The text of each badge and caption, in drawing order.
    var badgeTexts: [String] {
        badgeLayers.compactMap { ($0.sublayers?.first as? CATextLayer)?.string as? String }
    }

    init(stableID: StableID, metrics: FlowNodeMetrics = .shared) {
        self.stableID = stableID
        self.metrics = metrics
        super.init(frame: .zero)
        wantsLayer = true
        layer = rootLayer
        rootLayer.name = "node:\(stableID.rawValue)"
        configureLayers()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier(stableID.rawValue)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool {
        true
    }

    private func configureLayers() {
        for card in [CAShapeLayer(), CAShapeLayer()] {
            card.lineWidth = 1
            stackLayer.addSublayer(card)
        }
        ringLayer.fillColor = nil
        ringLayer.lineWidth = 2
        fillLayer.shadowColor = NSColor.black.cgColor
        fillLayer.shadowOpacity = Self.shadowOpacity
        fillLayer.shadowRadius = 3
        fillLayer.shadowOffset = CGSize(width: 0, height: 1)
        outlineLayer.fillColor = nil
        outlineLayer.lineCap = .round
        selectionLayer.fillColor = nil
        selectionLayer.lineWidth = 3
        selectionLayer.isHidden = true
        labelLayer.name = "label"
        labelLayer.alignmentMode = .center
        labelLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        labelLayer.font = metrics.font
        labelLayer.fontSize = metrics.font.pointSize
        labelLayer.isWrapped = false
        // What is drawn outside the node shares one backdrop layer, so the fill is the first shape a reader of the
        // layer tree finds.
        let backdrop = CALayer()
        backdrop.name = "backdrop"
        stackLayer.name = "stack"
        ringLayer.name = "ring"
        backdrop.addSublayer(stackLayer)
        backdrop.addSublayer(ringLayer)
        rootLayer.addSublayer(backdrop)
        let names = ["fill", "half-fill", "outline", "label", "selection", "badges"]
        let layers = [fillLayer, halfFillLayer, outlineLayer, labelLayer, selectionLayer, badgeContainer]
        for (name, layer) in zip(names, layers) {
            layer.name = name
            rootLayer.addSublayer(layer)
        }
    }

    /// Shows `node` with its decoration's state and cue in the palette's colors. Call it with the view's appearance
    /// current, because layer colors are resolved once.
    func configure(node: FlowNode, decoration: FlowNodeDecoration?, palette: FlowPalette) {
        configuration = (node, decoration, palette)
        Self.withoutAnimation { apply(node: node, decoration: decoration ?? FlowNodeDecoration(), palette: palette) }
    }

    /// The node's colors, laid over the canvas when the node is dimmed. Call it with the view's appearance current.
    private func nodeColors(
        for node: FlowNode,
        state: DeltaState?,
        palette: FlowPalette
    ) -> (fill: NSColor, halfFill: NSColor, stroke: NSColor, label: NSColor) {
        let fill = palette.fill(for: state, kind: node.kind)
        let halfFill = palette.halfFill(for: state ?? .retained)
        guard isDimmed else { return (fill, halfFill, palette.stroke(for: state), palette.label) }
        let canvas = NSColor.windowBackgroundColor
        let dimmedFill = FlowPalette.dimmed(fill, over: canvas)
        let dimmedHalfFill = FlowPalette.dimmed(halfFill, over: canvas)
        let fills = halfFillLayer.isHidden ? [dimmedFill] : [dimmedFill, dimmedHalfFill]
        return (
            dimmedFill,
            dimmedHalfFill,
            FlowPalette.dimmed(palette.stroke(for: state), over: canvas),
            FlowPalette.dimmedText(palette.label, on: fills) ?? palette.label
        )
    }

    private func badgeColors(fill: NSColor, text: NSColor) -> (fill: NSColor, text: NSColor) {
        isDimmed ? FlowPalette.dimmed(fill: fill, text: text, over: .windowBackgroundColor) : (fill, text)
    }

    private func apply(node: FlowNode, decoration: FlowNodeDecoration, palette: FlowPalette) {
        let cue = decoration.cue(for: node)
        let state = decoration.state
        label = node.label
        isJoin = node.synthesis.map { !$0.executesOwner } ?? false

        halfFillLayer.isHidden = !cue.isHalfFilled
        let colors = nodeColors(for: node, state: state, palette: palette)
        fillLayer.fillColor = colors.fill.cgColor
        fillLayer.shadowOpacity = isDimmed ? 0 : Self.shadowOpacity
        halfFillLayer.fillColor = colors.halfFill.cgColor
        let stroke = colors.stroke.cgColor
        outlineLayer.strokeColor = stroke
        outlineLayer.lineWidth = state == nil || state == .retained ? 1 : 1.5
        outlineLayer.lineDashPattern = switch cue.outline {
        case .solid: nil
        case .dashed: Self.dashedPattern
        case .dotted: Self.dottedPattern
        }
        if cue.outline == .dotted {
            outlineLayer.lineWidth = 2
        }
        ringLayer.strokeColor = stroke
        ringLayer.isHidden = !cue.hasRing
        stackLayer.isHidden = cue.summaryCount == nil
        for case let card as CAShapeLayer in stackLayer.sublayers ?? [] {
            card.fillColor = fillLayer.fillColor
            card.strokeColor = stroke
        }
        labelLayer.foregroundColor = colors.label.cgColor
        selectionLayer.strokeColor = NSColor.controlAccentColor.cgColor
        makeBadges(for: cue, palette: palette)
        setAccessibilityLabel(decoration.accessibilityLabel(for: node.label))
        setAccessibilityHelp(decoration.accessibilityHelp(for: node))
        layoutLayers()
    }

    private func makeBadges(for cue: FlowStateCue, palette: FlowPalette) {
        badgeLayers.forEach { $0.removeFromSuperlayer() }
        badgeLayers = cue.badges.map { badge in
            let isGlyph = badge == .added || badge == .removed
            let colors = badgeColors(fill: palette.badgeFill(badge), text: palette.badgeText(badge))
            return makeBadge(
                badge.text,
                fill: colors.fill,
                textColor: colors.text,
                font: isGlyph
                    ? NSFont.systemFont(ofSize: 13, weight: .bold)
                    : NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                name: "badge:\(badge.rawValue)"
            )
        }
        if let caption = cue.summaryText {
            let colors = badgeColors(fill: palette.badgeFill(nil), text: palette.badgeText(nil))
            badgeLayers.append(makeBadge(
                caption,
                fill: colors.fill,
                textColor: colors.text,
                font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                name: "badge:summary"
            ))
        }
        badgeLayers.forEach(badgeContainer.addSublayer)
    }

    private func makeBadge(_ text: String, fill: NSColor, textColor: NSColor, font: NSFont, name: String) -> CALayer {
        let badge = CALayer()
        badge.name = name
        badge.backgroundColor = fill.cgColor
        let textLayer = CATextLayer()
        textLayer.string = text
        textLayer.font = font
        textLayer.fontSize = font.pointSize
        textLayer.foregroundColor = textColor.cgColor
        textLayer.alignmentMode = .center
        textLayer.contentsScale = labelLayer.contentsScale
        badge.addSublayer(textLayer)
        let textSize = NSAttributedString(string: text, attributes: [.font: font]).size()
        let isGlyph = text.count == 1
        let size = isGlyph
            ? CGSize(width: Self.glyphBadgeSize, height: Self.glyphBadgeSize)
            : CGSize(width: (textSize.width + 12).rounded(.up), height: Self.textBadgeHeight)
        badge.bounds = CGRect(origin: .zero, size: size)
        badge.cornerRadius = size.height / 2
        let textHeight = textSize.height.rounded(.up)
        textLayer.frame = CGRect(x: 0, y: (size.height - textHeight) / 2, width: size.width, height: textHeight)
        return badge
    }

    /// Fits every layer to the view's bounds.
    func layoutLayers() {
        Self.withoutAnimation(fitLayers)
    }

    /// Does nothing until the view has a size, so a label is never laid out in a node with no room for it.
    private func fitLayers() {
        guard !bounds.isEmpty else { return }
        let radius = cornerRadius
        let path = Self.roundedPath(bounds, radius: radius)
        fillLayer.path = path
        fillLayer.shadowPath = path
        outlineLayer.path = path
        halfFillLayer.path = Self.leadingHalf(of: bounds, radius: radius)
        ringLayer.path = Self.roundedPath(
            bounds.insetBy(dx: -Self.ringInset, dy: -Self.ringInset),
            radius: radius + Self.ringInset
        )
        selectionLayer.path = Self.roundedPath(
            bounds.insetBy(dx: -Self.selectionInset, dy: -Self.selectionInset),
            radius: radius + Self.selectionInset
        )
        for (index, card) in (stackLayer.sublayers ?? []).enumerated() {
            let offset = Self.stackOffset * CGFloat(2 - index)
            (card as? CAShapeLayer)?.path = Self.roundedPath(bounds.offsetBy(dx: offset, dy: offset), radius: radius)
        }
        let hasCaption = badgeLayers.contains { $0.name == "badge:summary" }
        let full = metrics.layout(label, width: bounds.width, height: bounds.height)
        let insetHeight = max(0, bounds.height - Self.textBadgeHeight - Self.captionBottomInset)
        let inset = hasCaption ? metrics.layout(label, width: bounds.width, height: insetHeight) : full
        let captionInside = hasCaption && inset.lines.count == full.lines.count
        let labelHeight = captionInside ? insetHeight : bounds.height
        let layout = captionInside ? inset : full
        labelLayer.string = layout.text
        labelLayer.frame = CGRect(
            x: FlowNodeMetrics.horizontalPadding,
            y: ((labelHeight - layout.height) / 2).rounded(),
            width: max(0, bounds.width - 2 * FlowNodeMetrics.horizontalPadding),
            height: layout.height
        )
        placeBadges(captionInside: captionInside)
    }

    /// Glyph badges straddle the top edge near the trailing corner and coverage badges the bottom edge at the
    /// trailing corner. A summary's count moves to the bottom edge when an inset would cut a label line.
    private func placeBadges(captionInside: Bool) {
        var trailingTop = bounds.maxX - 14
        var trailingBottom = bounds.maxX - 10
        for badge in badgeLayers {
            let size = badge.bounds.size
            switch badge.name {
            case "badge:added", "badge:removed":
                badge.position = CGPoint(x: trailingTop, y: bounds.minY)
                trailingTop -= size.width + 4
            case "badge:summary":
                let bottom = captionInside ? bounds.maxY - Self.captionBottomInset - size.height / 2 : bounds.maxY
                badge.position = CGPoint(x: bounds.midX, y: bottom)
            default:
                badge.position = CGPoint(x: trailingBottom - size.width / 2, y: bounds.maxY)
                trailingBottom -= size.width + 4
            }
        }
    }

    /// Applies layer changes at once. The node's sublayers have no view to turn their implicit animations off.
    private static func withoutAnimation(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    private static func roundedPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let radius = max(0, min(radius, rect.width / 2, rect.height / 2))
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// The leading half of a rounded rectangle, rounded on its leading corners only.
    private static func leadingHalf(of rect: CGRect, radius: CGFloat) -> CGPath {
        let radius = max(0, min(radius, rect.width / 2, rect.height / 2))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX, y: rect.maxY),
            radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.midX, y: rect.maxY),
            radius: radius
        )
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    override func layout() {
        super.layout()
        layoutLayers()
    }

    /// Text layers draw their glyphs at a scale of their own, so they follow the window to a screen of another scale.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor else { return }
        Self.withoutAnimation {
            labelLayer.contentsScale = scale
            for badge in badgeLayers {
                badge.sublayers?.forEach { $0.contentsScale = scale }
            }
        }
    }

    private func updateSelectionRing() {
        Self.withoutAnimation { selectionLayer.isHidden = !isSelected || showsFocusRing }
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(stableID, true)
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect?(stableID, false)
        return true
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        super.setAccessibilityFocused(focused)
        if focused {
            onAccessibilityFocus?(stableID)
        }
    }

    /// Like Finder, a secondary click selects the node before showing its menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        onSelect?(stableID, false)
        return menuProvider?(stableID)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        onSelect?(stableID, false)
        guard let menu = menuProvider?(stableID) else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }
}
