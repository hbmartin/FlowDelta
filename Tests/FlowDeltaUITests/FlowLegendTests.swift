import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The legend draws each state's swatch in the review's appearance, and gives way to the function title, keeping its
/// swatches, before the title truncates.
@MainActor
final class FlowLegendTests: XCTestCase {
    func testLegendSwatchesRedrawInTheirNewAppearance() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        addTeardownBlock { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let swatch = LegendSwatch(state: .added)
        window.contentView?.addSubview(swatch)
        window.orderFront(nil)
        redisplay(window)
        XCTAssertEqual(swatch.lastDrawnAppearance, .aqua)
        let light = FlowPalette.light.fill(for: .added, kind: .basicBlock)
        let dark = FlowPalette.dark.fill(for: .added, kind: .basicBlock)
        try assertDrawn(renderedFill(of: swatch), nearer: light, than: dark, "aqua")

        window.appearance = NSAppearance(named: .darkAqua)
        redisplay(window)

        XCTAssertEqual(swatch.lastDrawnAppearance, .darkAqua, "The window's next display redraws the swatch")
        try assertDrawn(renderedFill(of: swatch), nearer: dark, than: light, "dark")
    }

    /// Lets a window on screen draw what needs drawing, as the next pass of the run loop would.
    private func redisplay(_ window: NSWindow) {
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    /// The function title truncates first, keeping its whole text in its tooltip and accessibility value: at the
    /// review's usual size the legend keeps its names, and it gives them up, keeping its swatches, only once the
    /// title is down to its least width.
    func testTheLegendKeepsItsNamesUntilTheTitleIsAtItsLeastWidth() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        addTeardownBlock { window.close() }
        let view = FlowDeltaReviewView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        view.autoresizingMask = [.width, .height]
        window.contentView = NSView(frame: view.frame)
        window.contentView?.addSubview(view)
        try view.display(makeShippingReport())
        window.layoutIfNeeded()

        let title = view.functionLabel
        let legend = try XCTUnwrap(view.descendants(of: NSView.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Legend"
        })
        func visibleNames() -> [String] {
            legend.descendants(of: NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        }
        func assertTitleBeforeLegend(_ width: CGFloat, line: UInt = #line) {
            let titleFrame = title.convert(title.bounds, to: view)
            XCTAssertLessThanOrEqual(titleFrame.maxX, legend.convert(legend.bounds, to: view).minX, line: line)
            XCTAssertEqual(title.toolTip, title.stringValue, "at \(width)", line: line)
            XCTAssertEqual(title.accessibilityValue() as? String, title.stringValue, "at \(width)", line: line)
        }
        let names = ["Added", "Removed", "Modified", "Affected"]

        XCTAssertTrue(title.stringValue.hasPrefix("shippingTotal("))
        XCTAssertLessThan(title.frame.width, title.intrinsicContentSize.width, "At 1280 the long title is cut")
        XCTAssertEqual(visibleNames(), names, "The legend keeps its names while the title can give way")
        assertTitleBeforeLegend(1280)

        window.setContentSize(NSSize(width: 1800, height: 820))
        window.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(title.frame.width, title.intrinsicContentSize.width - 0.5, "Room for all of it")
        XCTAssertEqual(visibleNames(), names)
        assertTitleBeforeLegend(1800)

        window.setContentSize(NSSize(width: 700, height: 820))
        window.layoutIfNeeded()
        XCTAssertEqual(visibleNames(), [], "The legend gives up its names")
        let namesWidth = legend.intrinsicContentSize.width - legend.frame.width
        XCTAssertGreaterThanOrEqual(title.frame.width, 219.5, "The title keeps its least width")
        XCTAssertLessThan(title.frame.width - namesWidth, 220, "The names would cut the title below its least width")
        XCTAssertEqual(legend.descendants(of: LegendSwatch.self).filter { !$0.isHiddenOrHasHiddenAncestor }.count, 4)
        for swatch in legend.descendants(of: LegendSwatch.self) {
            XCTAssertTrue(legend.bounds.contains(swatch.convert(swatch.bounds, to: legend)), "\(swatch.state)")
        }
        assertTitleBeforeLegend(700)
    }
}

/// Rendering a view as it shows on screen, for tests that check what is drawn rather than how it is configured.
@MainActor
extension XCTestCase {
    /// A rendered color, which the bitmap's color management shifts a little, is nearer one color than another.
    func assertDrawn(
        _ drawn: NSColor,
        nearer expected: NSColor,
        than other: NSColor,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        func distance(_ color: NSColor) -> CGFloat {
            guard let color = color.usingColorSpace(.sRGB), let drawn = drawn.usingColorSpace(.sRGB) else {
                return .infinity
            }
            return abs(color.redComponent - drawn.redComponent) + abs(color.greenComponent - drawn.greenComponent)
                + abs(color.blueComponent - drawn.blueComponent)
        }
        XCTAssertLessThan(distance(expected), distance(other), "\(message): drew \(drawn)", file: file, line: line)
    }

    /// A view drawn as it shows on screen.
    func rendered(_ view: NSView) throws -> NSBitmapImageRep {
        let representation = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: representation)
        return representation
    }

    /// The color a swatch draws a little inside its leading edge: its fill, or a modified swatch's half fill.
    func renderedFill(of swatch: LegendSwatch) throws -> NSColor {
        let representation = try rendered(swatch)
        let scale = CGFloat(representation.pixelsWide) / swatch.bounds.width
        let color = representation.colorAt(x: Int(5 * scale), y: Int(swatch.bounds.midY * scale))
        return try XCTUnwrap(color?.usingColorSpace(.sRGB))
    }
}
