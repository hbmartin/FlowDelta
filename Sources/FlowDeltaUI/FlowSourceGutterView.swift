import AppKit
import FlowDeltaCore
import Synchronization

/// The source pane's change gutter: a vertical ruler beside the text that draws each line's `FlowSourceMarks` at the
/// line's TextKit 1 line fragment, so the marks follow the text as it scrolls.
///
/// Each kind has a glyph, so marks read without color: `+` added, `−` removed, `~` modified, `○` affected and `!`
/// untested on a badge. A change also gets a bar in its state's color along the text, and lines the other side has
/// between two of this side's lines get an insertion or deletion wedge at the boundary. Colors come from
/// `FlowPalette`. Each marked line is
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
            elementsByLine = Dictionary(uniqueKeysWithValues: lineElements.map { ($0.line, $0) })
            visibleAccessibilityLines = []
            refreshVisibleAccessibilityFrames()
            needsDisplay = true
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Where each line of the text view's string starts, in UTF-16 offsets.
    private var lineStarts: [Int] = [0]
    /// One accessibility element per marked line, in line order.
    private var lineElements: [FlowSourceGutterLineElement] = []
    private var elementsByLine: [Int: FlowSourceGutterLineElement] = [:]
    private var visibleAccessibilityLines: Set<Int> = []
    private var refreshingAccessibilityFrames = false

    /// Reads the lines of the text view's new string.
    func textDidChange() {
        lineStarts = Self.lineStarts(of: textView?.string ?? "")
        lineElements.forEach { $0.clearFrames() }
        visibleAccessibilityLines = []
        needsLayout = true
        needsDisplay = true
    }

    /// Redraws the marks where the scrolled text now puts them, and tells assistive apps the lines moved.
    func clientViewDidScroll() {
        needsDisplay = true
        if !lineElements.isEmpty {
            refreshVisibleAccessibilityFrames()
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Publish only the marked lines around the viewport. TextKit can lay out a long file incrementally.
    func refreshVisibleAccessibilityFrames() {
        guard !lineElements.isEmpty, !bounds.isEmpty, !refreshingAccessibilityFrames else { return }
        refreshingAccessibilityFrames = true
        defer { refreshingAccessibilityFrames = false }
        let visible = Set(visibleLines(in: bounds).filter { elementsByLine[$0] != nil })
        for line in visibleAccessibilityLines.subtracting(visible) {
            elementsByLine[line]?.clearFrames()
        }
        for line in visible {
            elementsByLine[line]?.refreshFrames()
        }
        visibleAccessibilityLines = visible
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

    override func layout() {
        super.layout()
        refreshVisibleAccessibilityFrames()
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
                drawWedge(in: area, kind: mark.kind, color: color)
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

    private func drawWedge(in rect: NSRect, kind: FlowSourceMark.Kind, color: NSColor) {
        let path = NSBezierPath()
        let trailing = Column.wedge.maxX - 1
        let left = Column.wedge.minX
        let tip = NSPoint(x: kind == .added ? left : trailing, y: rect.midY)
        let base = kind == .added ? trailing : left
        path.move(to: NSPoint(x: base, y: rect.minY))
        path.line(to: tip)
        path.line(to: NSPoint(x: base, y: rect.maxY))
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
        let font = Self.glyphFont(size: rect.height - 3)
        let text = NSAttributedString(string: glyph, attributes: [.font: font, .foregroundColor: color])
        let size = text.size()
        text.draw(at: NSPoint(x: column.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    /// The glyph fonts made so far, by point size.
    private static var glyphFonts: [Int: NSFont] = [:]

    /// The font a glyph is drawn in for `size`: bold and monospaced, at `size` rounded to a whole point from 7 to 10.
    /// Each size is made once. When the system cannot make the monospaced font, the glyph is drawn in the bold system
    /// font rather than with no font at all.
    static func glyphFont(size: CGFloat) -> NSFont {
        let points = Int(min(10, max(7, size.rounded())))
        if let font = glyphFonts[points] {
            return font
        }
        let pointSize = CGFloat(points)
        let font = NSFont.monospacedSystemFontIfAvailable(ofSize: pointSize, weight: .bold)
            ?? .boldSystemFont(ofSize: pointSize)
        glyphFonts[points] = font
        return font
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

/// A marked line of the gutter, as assistive apps read it. Its line, label, role and parent are fixed when it is made,
/// so any thread may read them. On the main thread its frame is asked of the gutter each time, so it follows the line
/// as the text scrolls. On another thread, where the gutter's text cannot be laid out, its frame is the one read last
/// on the main thread. The gutter publishes frames for visible lines after layout and scrolling; a line it has not
/// laid out has no cached frame.
final class FlowSourceGutterLineElement: NSAccessibilityElement {
    /// A line's frame in the gutter and on screen.
    private struct Frames {
        static let zero = Frames(inGutter: .zero, onScreen: .zero)

        var inGutter: NSRect
        var onScreen: NSRect
    }

    let line: Int
    private let label: String
    private weak var gutter: FlowSourceGutterView?
    /// The frames published from the main thread.
    private let lastFrames = Mutex(Frames.zero)

    @MainActor
    init(line: Int, label: String, gutter: FlowSourceGutterView) {
        self.line = line
        self.label = label
        self.gutter = gutter
        super.init()
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .staticText
    }

    override func accessibilityLabel() -> String? {
        label
    }

    override func accessibilityParent() -> Any? {
        gutter
    }

    override func accessibilityFrameInParentSpace() -> NSRect {
        currentFrames().inGutter
    }

    override func accessibilityFrame() -> NSRect {
        currentFrames().onScreen
    }

    @MainActor
    func refreshFrames() {
        let current = Self.frames(ofLine: line, in: gutter)
        lastFrames.withLock { $0 = current }
    }

    func clearFrames() {
        lastFrames.withLock { $0 = .zero }
    }

    /// The line's frames: asked of the gutter on the main thread and kept for other threads, which get those kept.
    private func currentFrames() -> Frames {
        guard Thread.isMainThread else {
            return lastFrames.withLock { $0 }
        }
        let (gutter, line) = (gutter, line)
        let current = MainActor.assumeIsolated { Self.frames(ofLine: line, in: gutter) }
        lastFrames.withLock { $0 = current }
        return current
    }

    /// The line's rect in the gutter and on screen; the end of the file, which has no height, gets a point above and
    /// below.
    @MainActor
    private static func frames(ofLine line: Int, in gutter: FlowSourceGutterView?) -> Frames {
        guard let gutter, let rect = gutter.lineRect(forLine: line) else {
            return .zero
        }
        let frame = rect.isEmpty ? rect.insetBy(dx: 0, dy: -1) : rect
        return Frames(inGutter: frame, onScreen: NSAccessibility.screenRect(fromView: gutter, rect: frame))
    }
}

extension NSFont {
    /// The monospaced system font at `size` and `weight`, made from the system font's descriptor in the monospaced
    /// design, or nil when the system cannot make it.
    static func monospacedSystemFontIfAvailable(ofSize size: CGFloat, weight: NSFont.Weight) -> NSFont? {
        guard let descriptor = NSFont.systemFont(ofSize: size, weight: weight).fontDescriptor.withDesign(.monospaced)
        else { return nil }
        return NSFont(descriptor: descriptor, size: size)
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
