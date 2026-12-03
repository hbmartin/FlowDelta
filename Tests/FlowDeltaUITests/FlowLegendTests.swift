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

    /// The function title truncates last: at the review's usual size the legend gives up its names first and keeps
    /// its swatches, and it shows the names again when there is room.
    func testTheFunctionTitleKeepsItsTextBeforeTheLegendKeepsItsNames() throws {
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
        func assertTitleIsWhole(_ width: CGFloat, line: UInt = #line) {
            let needed = title.intrinsicContentSize.width
            XCTAssertGreaterThanOrEqual(
                title.frame.width,
                needed - 0.5,
                "at \(width): \(title.stringValue)",
                line: line
            )
            let titleFrame = title.convert(title.bounds, to: view)
            XCTAssertLessThanOrEqual(titleFrame.maxX, legend.convert(legend.bounds, to: view).minX, line: line)
        }

        XCTAssertTrue(title.stringValue.hasPrefix("shippingTotal("))
        assertTitleIsWhole(1280)
        XCTAssertEqual(visibleNames(), [], "The legend gives up its names first")
        XCTAssertEqual(legend.descendants(of: LegendSwatch.self).filter { !$0.isHiddenOrHasHiddenAncestor }.count, 4)
        XCTAssertGreaterThan(legend.frame.width, 0)

        window.setContentSize(NSSize(width: 1800, height: 820))
        window.layoutIfNeeded()
        assertTitleIsWhole(1800)
        XCTAssertEqual(visibleNames(), ["Added", "Removed", "Modified", "Affected"])

        window.setContentSize(NSSize(width: 1000, height: 820))
        window.layoutIfNeeded()
        XCTAssertLessThan(title.frame.width, title.intrinsicContentSize.width, "Only now does the title truncate")
        for swatch in legend.descendants(of: LegendSwatch.self) {
            XCTAssertTrue(legend.bounds.contains(swatch.convert(swatch.bounds, to: legend)), "\(swatch.state)")
        }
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
