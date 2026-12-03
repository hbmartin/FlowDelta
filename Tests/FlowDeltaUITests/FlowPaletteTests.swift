import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// One palette colors nodes, edges, the legend and the triage list. It is built on the Okabe–Ito hues, has a light
/// and a dark variant, and keeps every text it draws at WCAG AA contrast.
@MainActor
final class FlowPaletteTests: XCTestCase {
    private let variants: [(name: String, palette: FlowPalette, appearance: NSAppearance.Name)] = [
        ("light", .light, .aqua),
        ("dark", .dark, .darkAqua)
    ]

    func testStateHuesAreOkabeIto() {
        XCTAssertEqual(FlowPalette.hue(for: .added), FlowPalette.RGB(hex: 0x009E73), "bluish green")
        XCTAssertEqual(FlowPalette.hue(for: .removed), FlowPalette.RGB(hex: 0xD55E00), "vermillion")
        XCTAssertEqual(FlowPalette.hue(for: .modified), FlowPalette.RGB(hex: 0xE69F00), "orange")
        XCTAssertEqual(FlowPalette.hue(for: .affected), FlowPalette.RGB(hex: 0xCC79A7), "reddish purple")
        let okabeIto: Set<FlowPalette.RGB> = [
            .init(hex: 0xE69F00), .init(hex: 0x56B4E9), .init(hex: 0x009E73), .init(hex: 0xF0E442),
            .init(hex: 0x0072B2), .init(hex: 0xD55E00), .init(hex: 0xCC79A7)
        ]
        for state in [DeltaState.added, .removed, .modified, .affected] {
            XCTAssertTrue(okabeIto.contains(FlowPalette.hue(for: state)), state.rawValue)
        }
    }

    func testNodeLabelsMeetAAContrastOnEveryFill() {
        for (name, palette, _) in variants {
            for state in DeltaState.allCases {
                assertContrast(palette.label, palette.fill(for: state, kind: .basicBlock), "\(name) \(state)")
                assertContrast(palette.label, palette.halfFill(for: state), "\(name) half \(state)")
            }
            for kind in FlowNodeKind.allCases {
                assertContrast(palette.label, palette.fill(for: nil, kind: kind), "\(name) \(kind)")
            }
        }
    }

    func testBadgeTextMeetsAAContrastOnItsBadge() {
        for (name, palette, _) in variants {
            for badge in FlowStateCue.Badge.allCases {
                assertContrast(palette.badgeText(badge), palette.badgeFill(badge), "\(name) \(badge)")
            }
            assertContrast(palette.badgeText(nil), palette.badgeFill(nil), "\(name) summary caption")
        }
    }

    func testTriageAndLegendTextMeetsAAContrastOnItsBackground() {
        for (name, palette, appearance) in variants {
            // Triage rows alternate their backgrounds, which in Dark Aqua are translucent over the table's.
            let table = resolved(.controlBackgroundColor, in: appearance)
            let rows = [table] + NSColor.alternatingContentBackgroundColors.map {
                composited(resolved($0, in: appearance), over: table)
            }
            for (index, row) in rows.enumerated() {
                for kind in EntityChangeKind.allCases where kind != .unchanged {
                    assertContrast(palette.text(for: kind), row, "\(name) \(kind) on row background \(index)")
                }
            }
            // The legend sits in the function header, which draws the window background.
            let header = resolved(.windowBackgroundColor, in: appearance)
            let legendNames = resolved(ReviewLegend.nameColor, in: appearance)
            assertContrast(composited(legendNames, over: header), header, "\(name) legend names")
            for state in DeltaState.allCases {
                guard let glyph = LegendSwatch.glyphColors(for: state, in: palette) else { continue }
                assertContrast(glyph.text, glyph.background, "\(name) \(state) swatch glyph")
            }
        }
    }

    func testOutlinesAndEdgesStandOutFromTheCanvas() {
        for (name, palette, appearance) in variants {
            let canvas = resolved(.windowBackgroundColor, in: appearance)
            for state in DeltaState.allCases {
                assertContrast(palette.stroke(for: state), canvas, "\(name) \(state)", minimum: 3)
                assertContrast(
                    palette.edge(for: state, kind: .fallthrough, isBackEdge: false),
                    canvas,
                    "\(name) edge \(state)",
                    minimum: 3
                )
            }
            assertContrast(palette.edge(for: nil, kind: .dataDependency, isBackEdge: false), canvas, name, minimum: 3)
            assertContrast(palette.edge(for: nil, kind: .loopBack, isBackEdge: true), canvas, name, minimum: 3)
        }
    }

    func testAHalfFillIsVisibleWithoutColor() {
        for (name, palette, _) in variants {
            for state in DeltaState.allCases {
                let ratio = FlowPalette.contrast(
                    palette.fill(for: state, kind: .basicBlock),
                    palette.halfFill(for: state)
                )
                XCTAssertGreaterThanOrEqual(ratio ?? 0, 1.4, "\(name) \(state)")
            }
        }
    }

    func testHeaderAndInfoBarKeepTheirLabelsLegibleInBothAppearances() {
        for (name, palette, appearance) in variants {
            let label = resolved(.labelColor, in: appearance)
            let secondary = resolved(.secondaryLabelColor, in: appearance)
            for background in palette.headerGradient + palette.infoBarGradient {
                assertContrast(composited(label, over: background), background, "\(name) label")
                assertContrast(composited(secondary, over: background), background, "\(name) secondary", minimum: 3)
            }
            let source = palette.sourceHeader
            assertContrast(composited(secondary, over: source), source, "\(name) source title", minimum: 3)
        }
    }

    /// A color with no sRGB form has no luminance, so a contrast check on it fails rather than passing as black.
    func testAColorWithoutAnSRGBFormHasNoContrast() {
        let pattern = NSColor(patternImage: NSImage(size: NSSize(width: 1, height: 1)))
        XCTAssertNil(FlowPalette.relativeLuminance(pattern))
        XCTAssertNil(FlowPalette.contrast(pattern, .white))
        XCTAssertNil(FlowPalette.contrast(.white, pattern))
        XCTAssertEqual(try XCTUnwrap(FlowPalette.contrast(.black, .white)), 21, accuracy: 0.01)
    }

    func testThePaletteFollowsTheAppearance() {
        XCTAssertEqual(FlowPalette.resolved(for: NSAppearance(named: .aqua)), .light)
        XCTAssertEqual(FlowPalette.resolved(for: NSAppearance(named: .darkAqua)), .dark)
        XCTAssertEqual(FlowPalette.resolved(for: NSAppearance(named: .vibrantDark)), .dark)
        XCTAssertNotEqual(FlowPalette.light.label, FlowPalette.dark.label)

        let dynamic = FlowPalette.dynamic { $0.text(for: .added) }
        XCTAssertEqual(srgb(dynamic, in: .aqua), srgb(FlowPalette.light.text(for: .added), in: .aqua))
        XCTAssertEqual(srgb(dynamic, in: .darkAqua), srgb(FlowPalette.dark.text(for: .added), in: .darkAqua))
    }

    func testTriageColorsComeFromThePalette() {
        for kind in EntityChangeKind.allCases where kind != .unchanged {
            XCTAssertEqual(
                srgb(ReviewViewComponents.color(for: kind), in: .darkAqua),
                srgb(FlowPalette.dark.text(for: kind), in: .darkAqua),
                kind.rawValue
            )
        }
    }

    private func assertContrast(
        _ foreground: NSColor,
        _ background: NSColor,
        _ message: String,
        minimum: Double = 4.5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let ratio = FlowPalette.contrast(foreground, background) else {
            return XCTFail("\(message): a color has no sRGB form", file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(ratio, minimum, "\(message): \(ratio)", file: file, line: line)
    }

    /// A translucent color as it shows over an opaque one.
    private func composited(_ color: NSColor, over background: NSColor) -> NSColor {
        guard let top = color.usingColorSpace(.sRGB), let bottom = background.usingColorSpace(.sRGB) else {
            return color
        }
        let alpha = top.alphaComponent
        return NSColor(
            srgbRed: alpha * top.redComponent + (1 - alpha) * bottom.redComponent,
            green: alpha * top.greenComponent + (1 - alpha) * bottom.greenComponent,
            blue: alpha * top.blueComponent + (1 - alpha) * bottom.blueComponent,
            alpha: 1
        )
    }

    private func resolved(_ color: NSColor, in name: NSAppearance.Name) -> NSColor {
        var result = color
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            result = NSColor(cgColor: color.cgColor) ?? color
        }
        return result
    }

    private func srgb(_ color: NSColor, in name: NSAppearance.Name) -> [CGFloat] {
        guard let appearance = NSAppearance(named: name) else { return [] }
        var converted: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            converted = NSColor(cgColor: color.cgColor)?.usingColorSpace(.sRGB)
        }
        let components: [CGFloat] = [
            converted?.redComponent ?? -1,
            converted?.greenComponent ?? -1,
            converted?.blueComponent ?? -1
        ]
        return components.map { ($0 * 1000).rounded() / 1000 }
    }
}
