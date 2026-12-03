import AppKit
import FlowDeltaCore

/// The source pane's change gutter: a vertical ruler beside the text that draws each line's `FlowSourceMarks` at the
/// line's TextKit 1 line fragment, so the marks follow the text as it scrolls.
///
/// Each kind has a glyph, so marks read without color: `+` added, `−` removed, `~` modified, `○` affected and `!`
/// untested on a badge. A change also gets a bar in its state's color along the text, and lines the other side has
/// between two of this side's lines get a wedge at the boundary. Colors come from `FlowPalette`. Each marked line is
/// an accessibility element that reads its marks, such as "Line 3: lines removed above; modified, untested", with
/// the line's frame wherever the text has scrolled it.
@MainActor
final class FlowSourceGutterView: NSRulerView {
    /// The gutter's width.
    static let thickness: CGFloat = 24
    /// Where each part of a mark is drawn, across the gutter.
    enum Column {
        static let badge = NSRect(x: 2, y: 0, width: 9, height: 0)
        static let glyph = NSRect(x: 11, y: 0, width: 8, height: 0)
        static let bar = NSRect(x: 20, y: 0, width: 3, height: 0)
        static let wedge = NSRect(x: 16, y: 0, width: 8, height: 8)
    }

    /// The marks drawn, or nil for a pane without a changed file. Set it after `textDidChange()`.
    var marks: FlowSourceMarks? {
        didSet {
            lineElements = makeLineElements()
            needsDisplay = true
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Where each line of the text view's string starts, in UTF-16 offsets.
    private var lineStarts: [Int] = [0]
    /// One accessibility element per marked line, in line order.
    private var lineElements: [FlowSourceGutterLineElement] = []

    /// Reads the lines of the text view's new string.
    func textDidChange() {
        lineStarts = Self.lineStarts(of: textView?.string ?? "")
        needsDisplay = true
    }

    /// Redraws the marks where the scrolled text now puts them, and tells assistive apps the lines moved.
    func clientViewDidScroll() {
        needsDisplay = true
        if !lineElements.isEmpty {
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    init() {
        super.init(scrollView: nil, orientation: .verticalRuler)
        ruleThickness = Self.thickness
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
        setAccessibilityLabel("Change gutter")
        setAccessibilityIdentifier("FlowDelta.Review.SourceGutter")
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        ruleThickness = Self.thickness
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
    }

    private var textView: NSTextView? {
        clientView as? NSTextView
    }

    override var isFlipped: Bool {
        true
    }

    override var requiredThickness: CGFloat {
        Self.thickness
    }

    // MARK: Geometry

    /// The rect of `line` across the whole gutter, from the text view's line fragment for it; at the line count, an
    /// empty rect below the last line.
    func lineRect(forLine line: Int) -> NSRect? {
        guard let textView, let layoutManager = textView.layoutManager, line >= 0, line <= lineStarts.count
        else { return nil }
        var fragment: NSRect
        if line < lineStarts.count {
            fragment = fragmentRect(ofLine: line, in: layoutManager)
        } else {
            let last = fragmentRect(ofLine: lineStarts.count - 1, in: layoutManager)
            fragment = NSRect(x: last.minX, y: last.maxY, width: last.width, height: 0)
        }
        fragment.origin.y += textView.textContainerOrigin.y
        let converted = convert(fragment, from: textView)
        return NSRect(x: bounds.minX, y: converted.minY, width: bounds.width, height: converted.height)
    }

    /// The TextKit 1 line fragment of `line`, in text container coordinates. The empty line after a final newline,
    /// like an empty text, is the extra line fragment.
    private func fragmentRect(ofLine line: Int, in layoutManager: NSLayoutManager) -> NSRect {
        let start = lineStarts[line]
        guard start < textView?.textStorage?.length ?? 0 else {
            if let container = textView?.textContainer {
                layoutManager.ensureLayout(for: container)
            }
            return layoutManager.extraLineFragmentRect
        }
        let glyph = layoutManager.glyphIndexForCharacter(at: start)
        layoutManager.ensureLayout(forGlyphRange: NSRange(location: glyph, length: 1))
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    /// Where a mark is drawn: a line mark over its line's height, a mark between lines centered on the boundary
    /// above its line.
    func markRect(for mark: FlowSourceMark) -> NSRect? {
        guard let area = lineRect(forLine: mark.line) else { return nil }
        guard mark.isBetweenLines else { return area }
        let half = Column.wedge.height / 2
        return NSRect(x: area.minX, y: area.minY - half, width: area.width, height: Column.wedge.height)
    }

    /// The marks whose rects meet `dirtyRect`, with their rects, in `marks` order.
    func drawnMarks(in dirtyRect: NSRect) -> [(mark: FlowSourceMark, rect: NSRect)] {
        guard let marks else { return [] }
        return visibleLines(in: dirtyRect).flatMap { index in
            marks.marks(onLine: index).compactMap { mark in
                markRect(for: mark).flatMap { $0.intersects(dirtyRect) ? (mark, $0) : nil }
            }
        }
    }

    /// The lines whose marks may meet `rect` of the gutter: the lines of the glyphs beside it, with a line of slack on
    /// each side for wedges. Beside no glyph, above or below the text, they are the first and last lines and the end
    /// of the file, whose wedges reach past the text.
    private func visibleLines(in rect: NSRect) -> [Int] {
        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer
        else { return [] }
        var textRect = convert(rect, to: textView)
        textRect.origin.y -= textView.textContainerOrigin.y
        textRect.origin.x = 0
        textRect.size.width = max(1, container.size.width.isFinite ? container.size.width : textView.bounds.width)
        let glyphs = layoutManager.glyphRange(forBoundingRect: textRect, in: container)
        let end = lineStarts.count
        guard glyphs.length > 0 else {
            return Array(Set([0, max(0, end - 1), end])).sorted()
        }
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let first = line(containing: characters.location)
        let last = line(containing: max(characters.location, NSMaxRange(characters) - 1))
        return Array(max(0, first - 1) ... min(end, last + 1))
    }

    /// The line holding the UTF-16 offset `offset`.
    private func line(containing offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count
        while low < high {
            let middle = (low + high) / 2
            if lineStarts[middle] <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return max(0, low - 1)
    }

    private static func lineStarts(of text: String) -> [Int] {
        var starts = [0]
        var offset = 0
        for unit in text.utf16 {
            offset += 1
            if unit == 0x0A {
                starts.append(offset)
            }
        }
        return starts
    }

    // MARK: Drawing

    /// How many times the gutter has drawn.
    private(set) var drawCount = 0

    /// Draws only within the gutter: a cached display can ask for more than the gutter covers.
    override func draw(_ dirtyRect: NSRect) {
        let area = dirtyRect.intersection(bounds)
        guard !area.isEmpty else { return }
        drawCount += 1
        NSColor.textBackgroundColor.setFill()
        area.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: area.minY, width: 1, height: area.height).fill()
        drawHashMarksAndLabels(in: area)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let palette = FlowPalette.resolved(for: effectiveAppearance)
        for (mark, area) in drawnMarks(in: rect) {
            let color = palette.gutterColor(for: mark.kind)
            if mark.isBetweenLines {
                drawWedge(in: area, color: color)
            } else if mark.kind == .untested {
                drawBadge(in: area, palette: palette)
            } else {
                color.setFill()
                NSRect(x: Column.bar.minX, y: area.minY, width: Column.bar.width, height: area.height).fill()
                drawGlyph(Self.glyph(for: mark.kind), in: area, column: Column.glyph, color: color)
            }
        }
    }

    /// The glyph that names a kind without color.
    static func glyph(for kind: FlowSourceMark.Kind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "\u{2212}"
        case .modified: "~"
        case .affected: "\u{25CB}"
        case .untested: "!"
        }
    }

    private func drawWedge(in rect: NSRect, color: NSColor) {
        let path = NSBezierPath()
        let tip = NSPoint(x: Column.wedge.maxX - 1, y: rect.midY)
        path.move(to: NSPoint(x: Column.wedge.minX, y: rect.minY))
        path.line(to: tip)
        path.line(to: NSPoint(x: Column.wedge.minX, y: rect.maxY))
        path.close()
        color.setFill()
        path.fill()
    }

    private func drawBadge(in rect: NSRect, palette: FlowPalette) {
        let side = min(Column.badge.width, max(6, rect.height - 4))
        let badge = NSRect(x: Column.badge.minX, y: rect.midY - side / 2, width: Column.badge.width, height: side)
        palette.badgeFill(.untested).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 2, yRadius: 2).fill()
        drawGlyph(Self.glyph(for: .untested), in: badge, column: Column.badge, color: palette.badgeText(.untested))
    }

    private func drawGlyph(_ glyph: String, in rect: NSRect, column: NSRect, color: NSColor) {
        let font = NSFont.monospacedSystemFont(ofSize: min(10, max(7, rect.height - 3)), weight: .bold)
        let text = NSAttributedString(string: glyph, attributes: [.font: font, .foregroundColor: color])
        let size = text.size()
        text.draw(at: NSPoint(x: column.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    // MARK: Accessibility

    override func accessibilityChildren() -> [Any]? {
        lineAccessibilityElements()
    }

    /// One element per marked line, in line order, reading the line's marks. The same elements stay until the marks
    /// change.
    func lineAccessibilityElements() -> [NSAccessibilityElement] {
        lineElements
    }

    private func makeLineElements() -> [FlowSourceGutterLineElement] {
        guard let marks else { return [] }
        var seen = Set<Int>()
        return marks.marks.compactMap { mark in
            guard seen.insert(mark.line).inserted, let text = marks.accessibilityText(forLine: mark.line) else {
                return nil
            }
            return FlowSourceGutterLineElement(line: mark.line, label: text, gutter: self)
        }
    }
}

/// A marked line of the gutter, as assistive apps read it. Its frame is asked of the gutter each time, so it follows
/// the line as the text scrolls. Assistive apps ask on the main thread.
final class FlowSourceGutterLineElement: NSAccessibilityElement {
    let line: Int
    private weak var gutter: FlowSourceGutterView?

    @MainActor
    init(line: Int, label: String, gutter: FlowSourceGutterView) {
        self.line = line
        self.gutter = gutter
        super.init()
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(label)
        setAccessibilityParent(gutter)
    }

    override func accessibilityFrameInParentSpace() -> NSRect {
        let (gutter, line) = (gutter, line)
        return MainActor.assumeIsolated { Self.frame(ofLine: line, in: gutter) }
    }

    override func accessibilityFrame() -> NSRect {
        let (gutter, line) = (gutter, line)
        return MainActor.assumeIsolated {
            guard let gutter else { return .zero }
            return NSAccessibility.screenRect(fromView: gutter, rect: Self.frame(ofLine: line, in: gutter))
        }
    }

    /// The line's rect in the gutter; the end of the file, which has no height, gets a point above and below.
    @MainActor
    private static func frame(ofLine line: Int, in gutter: FlowSourceGutterView?) -> NSRect {
        guard let rect = gutter?.lineRect(forLine: line) else { return .zero }
        return rect.isEmpty ? rect.insetBy(dx: 0, dy: -1) : rect
    }
}

extension FlowPalette {
    /// The color a gutter draws a mark of `kind` in: a change in its delta state's outline color, which keeps 3:1
    /// contrast on the text background, and untested in the coverage badge's color.
    func gutterColor(for kind: FlowSourceMark.Kind) -> NSColor {
        switch kind {
        case .added: stroke(for: .added)
        case .removed: stroke(for: .removed)
        case .modified: stroke(for: .modified)
        case .affected: stroke(for: .affected)
        case .untested: badgeFill(.untested)
        }
    }
}
