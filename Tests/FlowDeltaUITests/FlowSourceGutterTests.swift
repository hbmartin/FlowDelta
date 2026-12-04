import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The source pane lays its text out with TextKit 1 and draws a change gutter beside it: each mark at its line's
/// line fragment, following the text as it scrolls, with a glyph per kind and a readable accessibility element per
/// marked line.
@MainActor
final class FlowSourceGutterTests: XCTestCase {
    private typealias Mark = FlowSourceMark

    func testTheSourcePaneUsesTextKit1WithAGutterRuler() throws {
        let pane = FlowSourceView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))

        XCTAssertNil(pane.textView.textLayoutManager, "TextKit 2 is off")
        XCTAssertNotNil(pane.textView.layoutManager)
        let scrollView = try XCTUnwrap(pane.textView.enclosingScrollView)
        XCTAssertTrue(scrollView.verticalRulerView === pane.gutterView)
        XCTAssertTrue(scrollView.hasVerticalRuler)
        XCTAssertTrue(scrollView.rulersVisible)
        XCTAssertTrue(pane.gutterView.clientView === pane.textView)
        XCTAssertEqual(pane.gutterView.requiredThickness, FlowSourceGutterView.thickness)
    }

    func testTheTextStartsBesideTheGutterAndScrollsToItsLongestLine() throws {
        let long = String(repeating: "wide ", count: 200)
        for text in ["func a() {}\nlet b = 1", "func a() {}\n\(long)"] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let pane = FlowSourceView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
            pane.translatesAutoresizingMaskIntoConstraints = true
            window.contentView = pane
            pane.display(
                SourceSnapshot(path: "A.swift", revision: RevisionIdentity("t"), language: .swift, text: text),
                title: "Target source"
            )
            window.layoutIfNeeded()

            let scrollView = try XCTUnwrap(pane.textView.enclosingScrollView)
            let leading = pane.textView.convert(NSPoint.zero, to: scrollView).x
            XCTAssertEqual(leading, pane.gutterView.frame.maxX, accuracy: 0.5, "No text under the gutter")
            let used = try XCTUnwrap(pane.textView.layoutManager?.usedRect(for: XCTUnwrap(pane.textView.textContainer)))
            XCTAssertGreaterThanOrEqual(pane.textView.frame.width, used.width, "The longest line can be scrolled to")
        }
    }

    func testThePaneAsksForMarksForEachSnapshotItShows() {
        let pane = FlowSourceView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        var asked: [String] = []
        pane.marksProvider = { snapshot in
            asked.append(snapshot.path)
            return FlowSourceMarks(
                path: snapshot.path,
                side: .target,
                lineCount: 3,
                marks: [Mark(kind: .added, line: 1)]
            )
        }

        pane.display(snapshot(lines: 3), title: "Target source")
        XCTAssertEqual(asked, ["Lines.swift"])
        XCTAssertEqual(pane.displayedMarks?.marks, [Mark(kind: .added, line: 1)])

        pane.display(nil, title: "Source")
        XCTAssertNil(pane.displayedMarks)
        pane.marksProvider = nil
        pane.display(snapshot(lines: 3), title: "Target source")
        XCTAssertNil(pane.displayedMarks)
    }

    func testMarksSitAtTheirLinesFragments() throws {
        let (pane, gutter) = try makePane(lines: 12, marks: [
            Mark(kind: .added, line: 0),
            Mark(kind: .removed, line: 3, isBetweenLines: true),
            Mark(kind: .modified, line: 3),
            Mark(kind: .untested, line: 3),
            Mark(kind: .affected, line: 11),
            Mark(kind: .removed, line: 12, isBetweenLines: true)
        ])

        for line in [0, 3, 11] {
            let expected = try fragment(ofLine: line, in: pane.textView, convertedTo: gutter)
            let rect = try XCTUnwrap(gutter.lineRect(forLine: line))
            XCTAssertEqual(rect.minY, expected.minY, accuracy: 0.5, "line \(line)")
            XCTAssertEqual(rect.height, expected.height, accuracy: 0.5, "line \(line)")
            XCTAssertEqual(rect.width, gutter.bounds.width)
        }
        let line3 = try fragment(ofLine: 3, in: pane.textView, convertedTo: gutter)
        let wedge = try XCTUnwrap(gutter.markRect(for: Mark(kind: .removed, line: 3, isBetweenLines: true)))
        XCTAssertEqual(wedge.midY, line3.minY, accuracy: 0.5, "A deletion sits on the boundary above its line")
        let last = try fragment(ofLine: 11, in: pane.textView, convertedTo: gutter)
        let end = try XCTUnwrap(gutter.markRect(for: Mark(kind: .removed, line: 12, isBetweenLines: true)))
        XCTAssertEqual(end.midY, last.maxY, accuracy: 0.5, "A deletion at the end sits below the last line")
        XCTAssertGreaterThan(line3.minY, try fragment(ofLine: 0, in: pane.textView, convertedTo: gutter).maxY - 0.5)

        let drawn = gutter.drawnMarks(in: gutter.bounds)
        XCTAssertEqual(drawn.map(\.mark), try XCTUnwrap(pane.displayedMarks).marks)
    }

    func testMarksAreDrawnInTheirColorsAtTheirLines() throws {
        let (pane, gutter) = try makePane(lines: 8, marks: [
            Mark(kind: .added, line: 1),
            Mark(kind: .modified, line: 4),
            Mark(kind: .untested, line: 6)
        ])
        let palette = FlowPalette.resolved(for: gutter.effectiveAppearance)
        let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
        gutter.cacheDisplay(in: gutter.bounds, to: bitmap)

        func pixel(_ column: NSRect, line: Int) throws -> NSColor {
            let rect = try fragment(ofLine: line, in: pane.textView, convertedTo: gutter)
            let scale = CGFloat(bitmap.pixelsWide) / gutter.bounds.width
            let color = try XCTUnwrap(bitmap.colorAt(x: Int(column.midX * scale), y: Int(rect.midY * scale)))
            return try XCTUnwrap(color.usingColorSpace(.sRGB))
        }
        try assertColor(pixel(FlowSourceGutterView.Column.bar, line: 1), palette.gutterColor(for: .added))
        try assertColor(pixel(FlowSourceGutterView.Column.bar, line: 4), palette.gutterColor(for: .modified))
        try assertColor(pixel(FlowSourceGutterView.Column.bar, line: 2), NSColor.textBackgroundColor)
        let badge = try pixel(NSRect(x: FlowSourceGutterView.Column.badge.minX + 1, y: 0, width: 0, height: 0), line: 6)
        assertColor(badge, palette.gutterColor(for: .untested))
    }

    func testMarksFollowTheTextWhenItScrolls() throws {
        let (pane, gutter) = try makePane(lines: 300, marks: [Mark(kind: .modified, line: 250)])
        let mark = Mark(kind: .modified, line: 250)
        XCTAssertEqual(gutter.drawnMarks(in: gutter.bounds).map(\.mark), [], "Line 251 starts below the pane")
        let before = try XCTUnwrap(gutter.markRect(for: mark))

        let range = NSRange(location: (pane.textView.string as NSString).range(of: "line 251").location, length: 0)
        pane.textView.scrollRangeToVisible(range)
        pane.layoutSubtreeIfNeeded()

        let after = try XCTUnwrap(gutter.markRect(for: mark))
        let expected = try fragment(ofLine: 250, in: pane.textView, convertedTo: gutter)
        XCTAssertEqual(after.minY, expected.minY, accuracy: 0.5)
        XCTAssertNotEqual(after.minY, before.minY, accuracy: 1, "The mark moved with the text")
        XCTAssertTrue(gutter.bounds.intersects(after))
        XCTAssertEqual(gutter.drawnMarks(in: gutter.bounds).map(\.mark), [mark])
    }

    func testScrollingRedrawsTheGutter() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let pane = FlowSourceView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        pane.translatesAutoresizingMaskIntoConstraints = true
        window.contentView = pane
        pane.marksProvider = { snapshot in
            FlowSourceMarks(path: snapshot.path, side: .target, lineCount: 300, marks: [Mark(kind: .added, line: 250)])
        }
        pane.display(snapshot(lines: 300), title: "Target source")
        window.layoutIfNeeded()
        window.displayIfNeeded()
        // The pane is layer-backed: the gutter's layer draws it.
        let layer = try XCTUnwrap(pane.gutterView.layer)
        layer.displayIfNeeded()
        let drawn = pane.gutterView.drawCount
        XCTAssertGreaterThan(drawn, 0)
        XCTAssertFalse(layer.needsDisplay())

        let range = NSRange(location: (pane.textView.string as NSString).range(of: "line 251").location, length: 0)
        pane.textView.scrollRangeToVisible(range)

        XCTAssertTrue(layer.needsDisplay(), "The marks move with the text")
        layer.displayIfNeeded()
        XCTAssertEqual(pane.gutterView.drawCount, drawn + 1)
    }

    func testARedrawBesideNoTextKeepsTheEndOfFileWedge() throws {
        for ending in ["", "\n"] {
            let end = Mark(kind: .removed, line: 6, isBetweenLines: true)
            let (pane, gutter) = try makePane(lines: 6, ending: ending, marks: [Mark(kind: .added, line: 0), end])
            let last = try fragment(ofLine: 5, in: pane.textView, convertedTo: gutter)
            let wedge = try XCTUnwrap(gutter.markRect(for: end))
            XCTAssertEqual(wedge.midY, last.maxY, accuracy: 0.5, ending.debugDescription)

            let below = NSRect(x: 0, y: last.maxY + 0.5, width: gutter.bounds.width, height: 2)
            XCTAssertEqual(gutter.drawnMarks(in: below).map(\.mark), [end], ending.debugDescription)
            let above = NSRect(x: 0, y: 0, width: gutter.bounds.width, height: 2)
            XCTAssertEqual(gutter.drawnMarks(in: above).map(\.mark), [], ending.debugDescription)
        }
    }

    func testLineElementsStayAndFollowTheirLinesAsTheTextScrolls() throws {
        let (pane, gutter) = try makePane(lines: 300, marks: [Mark(kind: .modified, line: 250)])
        let element = try XCTUnwrap(gutter.lineAccessibilityElements().first)
        let before = element.accessibilityFrameInParentSpace()
        XCTAssertEqual(before, try XCTUnwrap(gutter.lineRect(forLine: 250)))

        let range = NSRange(location: (pane.textView.string as NSString).range(of: "line 251").location, length: 0)
        pane.textView.scrollRangeToVisible(range)
        pane.layoutSubtreeIfNeeded()

        XCTAssertTrue(gutter.lineAccessibilityElements().first === element, "The same element")
        XCTAssertTrue((gutter.accessibilityChildren()?.first as AnyObject?) === element)
        let after = element.accessibilityFrameInParentSpace()
        XCTAssertEqual(after, try XCTUnwrap(gutter.lineRect(forLine: 250)))
        XCTAssertNotEqual(after.minY, before.minY, accuracy: 1, "The element moved with its line")
    }

    func testEqualMarksLeaveTheGutterAlone() throws {
        let (pane, gutter) = try makePane(lines: 6, marks: [Mark(kind: .added, line: 0)])
        let element = try XCTUnwrap(gutter.lineAccessibilityElements().first)

        pane.reloadMarks()
        pane.display(snapshot(lines: 6), title: "Target source")

        XCTAssertTrue(gutter.lineAccessibilityElements().first === element, "The gutter kept its marks")
        pane.marksProvider = nil
        XCTAssertNil(pane.displayedMarks)
        XCTAssertEqual(gutter.lineAccessibilityElements().count, 0)
    }

    func testTheReviewReusesMarksMadeFromTheSameInputs() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        let made = view.sourceView.marksMadeCount
        let elements = view.sourceView.gutterView.lineAccessibilityElements()
        XCTAssertFalse(elements.isEmpty)

        view.restoreCurrentFunctionSource()
        view.restoreCurrentFunctionSource()

        XCTAssertEqual(view.sourceView.marksMadeCount, made, "Equal inputs make no marks")
        XCTAssertTrue(view.sourceView.gutterView.lineAccessibilityElements().elementsEqual(elements, by: ===))

        view.setNoise(.hideCosmetic)
        XCTAssertEqual(view.sourceView.marksMadeCount, made + 1, "Another noise policy makes the marks again")
    }

    func testEachMarkedLineIsAnAccessibilityElement() throws {
        let (_, gutter) = try makePane(lines: 6, marks: [
            Mark(kind: .added, line: 0),
            Mark(kind: .removed, line: 2, isBetweenLines: true),
            Mark(kind: .modified, line: 2),
            Mark(kind: .untested, line: 2),
            Mark(kind: .removed, line: 6, isBetweenLines: true)
        ])

        let elements = gutter.lineAccessibilityElements()
        XCTAssertEqual(elements.map { $0.accessibilityLabel() }, [
            "Line 1: added",
            "Line 3: lines removed above; modified, untested",
            "End of file: lines removed"
        ])
        for element in elements {
            XCTAssertEqual(element.accessibilityRole(), .staticText)
            XCTAssertTrue(element.accessibilityParent() as AnyObject === gutter)
            XCTAssertGreaterThan(element.accessibilityFrameInParentSpace().height, 0)
        }
        XCTAssertEqual(gutter.accessibilityChildren()?.count, 3)
        XCTAssertEqual(gutter.accessibilityLabel(), "Change gutter")
    }

    /// Assistive apps can read visible geometry even if they have never asked for a frame on the main thread.
    func testALineElementCanBeReadOffTheMainThread() async throws {
        let (pane, gutter) = try makePane(lines: 300, marks: [
            Mark(kind: .modified, line: 3), Mark(kind: .added, line: 250)
        ])
        let elements = gutter.lineAccessibilityElements().compactMap { $0 as? FlowSourceGutterLineElement }
        let start = try OffMainRequest(element: XCTUnwrap(elements.first))
        let end = try OffMainRequest(element: XCTUnwrap(elements.last))
        let before = await Task.detached { start.element.read() }.value
        XCTAssertFalse(before.onMainThread)
        XCTAssertEqual(before.label, "Line 4: modified")
        XCTAssertEqual(before.role, .staticText)
        XCTAssertEqual(before.parent, ObjectIdentifier(gutter))
        XCTAssertGreaterThan(before.frameInParent.height, 0)
        XCTAssertEqual(before.frameInParent, try XCTUnwrap(gutter.lineRect(forLine: 3)))
        let notYetVisible = await Task.detached { end.element.read() }.value
        XCTAssertEqual(notYetVisible.frameInParent, .zero)

        let range = NSRange(location: (pane.textView.string as NSString).range(of: "line 251").location, length: 0)
        pane.textView.scrollRangeToVisible(range)
        pane.layoutSubtreeIfNeeded()
        let offAfter = await Task.detached { end.element.read() }.value
        XCTAssertFalse(offAfter.onMainThread)
        XCTAssertEqual(offAfter.frameInParent, try XCTUnwrap(gutter.lineRect(forLine: 250)))
        XCTAssertGreaterThan(offAfter.frameInParent.height, 0)
        XCTAssertEqual(offAfter.label, "Line 251: added")
    }

    /// Marks near the end of a long file leave its text to be laid out as it is shown: making the line elements
    /// asks nothing of the layout manager.
    func testMarkingALongFileLeavesItsTextUnlaidOut() throws {
        let lines = 1500
        let pane = FlowSourceView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        let marks = [Mark(kind: .modified, line: lines - 2), Mark(kind: .added, line: lines - 1)]
        pane.marksProvider = { snapshot in
            FlowSourceMarks(path: snapshot.path, side: .target, lineCount: lines, marks: marks)
        }
        pane.display(snapshot(lines: lines), title: "Target source")

        XCTAssertEqual(pane.gutterView.lineAccessibilityElements().count, 2)
        let layoutManager = try XCTUnwrap(pane.textView.layoutManager)
        let length = pane.textView.string.utf16.count
        XCTAssertLessThan(layoutManager.firstUnlaidCharacterIndex(), length / 10, "Laid out of \(length)")
    }

    /// The glyph's font follows the line's height from 7 to 10 points, so a taller line draws a larger glyph.
    func testGlyphsDrawAtEachFontSizeTheLineHeightGives() throws {
        let heights: [CGFloat] = [10, 11, 12, 13]
        let marks = heights.indices.map { Mark(kind: .added, line: $0) }
        let (pane, gutter) = try makePane(lines: heights.count, marks: marks)
        let storage = try XCTUnwrap(pane.textView.textStorage)
        let text = storage.string as NSString
        var start = 0
        for height in heights {
            let range = text.lineRange(for: NSRange(location: start, length: 0))
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            storage.addAttribute(.paragraphStyle, value: style, range: range)
            start = NSMaxRange(range)
        }
        pane.layoutSubtreeIfNeeded()
        for (line, height) in heights.enumerated() {
            XCTAssertEqual(try XCTUnwrap(gutter.lineRect(forLine: line)).height, height, accuracy: 0.01)
        }

        let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
        gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / gutter.bounds.width
        let background = try XCTUnwrap(NSColor.textBackgroundColor.usingColorSpace(.sRGB))
        let inkHeights = try heights.indices.map { line in
            let rect = try XCTUnwrap(gutter.lineRect(forLine: line))
            let column = FlowSourceGutterView.Column.glyph
            var rows = Set<Int>()
            for y in Int((rect.minY * scale).rounded(.up)) ..< Int((rect.maxY * scale).rounded(.down)) {
                for x in Int(column.minX * scale) ..< Int(column.maxX * scale) {
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    if abs(color.redComponent - background.redComponent) > 0.25
                        || abs(color.greenComponent - background.greenComponent) > 0.25
                        || abs(color.blueComponent - background.blueComponent) > 0.25
                    {
                        rows.insert(y)
                    }
                }
            }
            return rows.count
        }
        XCTAssertTrue(inkHeights.allSatisfy { $0 > 0 }, "Each line draws its glyph: \(inkHeights)")
        XCTAssertEqual(inkHeights, inkHeights.sorted(), "A taller line never draws a smaller glyph: \(inkHeights)")
        XCTAssertGreaterThan(try XCTUnwrap(inkHeights.last), try XCTUnwrap(inkHeights.first), "\(inkHeights)")
    }

    /// Each glyph size's font is made once, bold and monospaced, at a whole point size from 7 to 10.
    func testGlyphFontsAreMadeOncePerSize() {
        let sizes: [(asked: CGFloat, points: CGFloat)] = [
            (-4, 7), (.nan, 7), (6.4, 7), (7, 7), (7.4, 7), (7.6, 8), (8, 8), (9, 9), (9.5, 10), (10, 10), (40, 10),
            (.infinity, 10)
        ]
        for (asked, points) in sizes {
            let font = FlowSourceGutterView.glyphFont(size: asked)
            XCTAssertEqual(font.pointSize, points, "\(asked)")
            XCTAssertTrue(font.isFixedPitch, "\(asked)")
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold), "\(asked)")
            XCTAssertTrue(font === FlowSourceGutterView.glyphFont(size: points), "\(asked) reuses the \(points) font")
        }
        let plain = FlowSourceView.plainTextFont
        XCTAssertEqual(plain.pointSize, 12)
        XCTAssertTrue(plain.isFixedPitch)
        XCTAssertTrue(plain === FlowSourceView.plainTextFont)
    }

    func testEachKindHasItsOwnGlyph() {
        let glyphs = Mark.Kind.allCases.map(FlowSourceGutterView.glyph(for:))
        XCTAssertEqual(Set(glyphs).count, Mark.Kind.allCases.count)
        XCTAssertEqual(glyphs, ["+", "\u{2212}", "~", "\u{25CB}", "!"])
        for appearance in [NSAppearance(named: .aqua), NSAppearance(named: .darkAqua)] {
            let palette = FlowPalette.resolved(for: appearance)
            let colors = Mark.Kind.allCases.map { palette.gutterColor(for: $0) }
            XCTAssertEqual(Set(colors.map(\.description)).count, colors.count)
        }
    }

    func testBetweenLineInsertionAndRemovalDrawOppositeWedges() throws {
        let insertion = Mark(kind: .added, line: 2, isBetweenLines: true)
        let removal = Mark(kind: .removed, line: 4, isBetweenLines: true)
        let (_, gutter) = try makePane(lines: 8, marks: [insertion, removal])
        let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
        gutter.cacheDisplay(in: gutter.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / gutter.bounds.width
        let column = FlowSourceGutterView.Column.wedge
        let colors = FlowPalette.resolved(for: gutter.effectiveAppearance)

        func pixel(_ mark: Mark, x: CGFloat) throws -> NSColor {
            let area = try XCTUnwrap(gutter.markRect(for: mark))
            let y = area.minY + 1.5
            return try XCTUnwrap(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
        }
        let left = column.minX + 1
        let right = column.maxX - 2
        try assertColor(pixel(insertion, x: right), colors.gutterColor(for: .added))
        try assertColor(pixel(removal, x: left), colors.gutterColor(for: .removed))
        try assertColor(pixel(insertion, x: left), .textBackgroundColor)
        try assertColor(pixel(removal, x: right), .textBackgroundColor)
    }

    func testTheReviewGutterMarksTheSideOnScreen() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let report = try makeShippingReport()
        view.display(report)

        let target = try XCTUnwrap(view.sourceView.displayedMarks)
        XCTAssertEqual(target.side, .target)
        XCTAssertEqual(target.path, "Sources/Checkout/Shipping.swift")
        XCTAssertEqual(target.marks(onLine: 1).map(\.kind), [.added], "The added guard")
        XCTAssertEqual(target.marks(onLine: 0), [], "The declaration's flow did not change")

        let legacy = try XCTUnwrap(view.rows.firstIndex {
            $0.entity?.function?.displayName.hasPrefix("legacyDiscount") == true
        })
        view.selectTriageRow(legacy)
        let removed = try XCTUnwrap(view.currentProjection?.nodeDeltas.values.first {
            $0.new == nil && $0.old?.sourceRanges.isEmpty == false
        })
        view.selectGraphNode(withStableID: removed.id.rawValue)
        XCTAssertEqual(view.sourceView.displayedTitle, "Base source")
        let base = try XCTUnwrap(view.sourceView.displayedMarks)
        XCTAssertEqual(base.side, .base)
        let line = try XCTUnwrap(removed.old?.sourceRanges.first?.start.line)
        XCTAssertEqual(base.marks(onLine: line).map(\.kind), [.removed])
    }

    // MARK: Helpers

    /// `lines` lines, "line 1" and on, then `ending`.
    private func snapshot(lines: Int, ending: String = "") -> SourceSnapshot {
        SourceSnapshot(
            path: "Lines.swift",
            revision: RevisionIdentity("target"),
            language: .swift,
            text: (1 ... lines).map { "line \($0)" }.joined(separator: "\n") + ending
        )
    }

    /// A laid-out pane showing `lines` lines with `marks` in its gutter.
    private func makePane(
        lines: Int,
        ending: String = "",
        marks: [Mark]
    ) throws -> (FlowSourceView, FlowSourceGutterView) {
        let pane = FlowSourceView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        pane.marksProvider = { snapshot in
            FlowSourceMarks(path: snapshot.path, side: .target, lineCount: lines, marks: marks)
        }
        pane.display(snapshot(lines: lines, ending: ending), title: "Target source")
        pane.layoutSubtreeIfNeeded()
        let gutter = pane.gutterView
        XCTAssertGreaterThan(gutter.bounds.height, 0)
        return (pane, gutter)
    }

    /// The TextKit 1 line fragment of `line`, in `view`'s coordinates.
    private func fragment(ofLine line: Int, in textView: NSTextView, convertedTo view: NSView) throws -> NSRect {
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let text = textView.string as NSString
        var start = 0
        for _ in 0 ..< line {
            start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
        }
        let glyph = layoutManager.glyphIndexForCharacter(at: start)
        var rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        rect.origin.y += textView.textContainerOrigin.y
        return view.convert(rect, from: textView)
    }

    private func assertColor(_ actual: NSColor, _ expected: NSColor, line: UInt = #line) {
        guard let expected = expected.usingColorSpace(.sRGB) else {
            return XCTFail("No sRGB color", line: line)
        }
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.03, line: line)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.03, line: line)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.03, line: line)
    }
}

/// Hands a line element to another thread, as an assistive app's request can.
private struct OffMainRequest: @unchecked Sendable {
    let element: FlowSourceGutterLineElement
}

/// What an assistive app reads of a line element, and whether it read on the main thread.
private struct ElementReading: Sendable {
    let onMainThread: Bool
    let label: String?
    let role: NSAccessibility.Role?
    let parent: ObjectIdentifier?
    let frameInParent: NSRect
    let frame: NSRect
}

private extension FlowSourceGutterLineElement {
    /// Reads the element as an assistive app does, on the calling thread.
    func read() -> ElementReading {
        ElementReading(
            onMainThread: Thread.isMainThread,
            label: accessibilityLabel(),
            role: accessibilityRole(),
            parent: (accessibilityParent() as AnyObject?).map(ObjectIdentifier.init),
            frameInParent: accessibilityFrameInParentSpace(),
            frame: accessibilityFrame()
        )
    }
}
