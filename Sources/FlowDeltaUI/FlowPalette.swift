import AppKit
import FlowDeltaCore

/// The review's one set of colors: node fills and outlines, edges, badges, the legend and the triage list.
///
/// The delta states use the Okabe–Ito hues, which stay distinct under the common color-vision deficiencies: added is
/// bluish green, removed vermillion, modified orange and affected reddish purple; data dependencies are sky blue and
/// back edges blue. Each state also has a cue that needs no color (`FlowStateCue`).
///
/// A light and a dark variant derive every color from those hues by the same rules, so node labels keep WCAG AA
/// contrast (4.5:1) on every fill and outlines keep 3:1 on the canvas. Layer colors are resolved once, so views pick
/// a variant with `resolved(for:)` from their own `effectiveAppearance`; text in AppKit controls uses `dynamic(_:)`.
struct FlowPalette: Hashable, Sendable {
    /// An sRGB color, mixed in sRGB.
    struct RGB: Hashable, Sendable {
        let red: Double
        let green: Double
        let blue: Double

        init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        /// The color in sRGB, without its alpha, or nil when it has no sRGB form. A dynamic color resolves in the
        /// current drawing appearance.
        init?(_ color: NSColor) {
            guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
            self.init(
                red: Double(srgb.redComponent),
                green: Double(srgb.greenComponent),
                blue: Double(srgb.blueComponent)
            )
        }

        init(hex: UInt32) {
            self.init(
                red: Double((hex >> 16) & 0xFF) / 255,
                green: Double((hex >> 8) & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255
            )
        }

        /// This color laid over `base` at `amount` opacity.
        func mixed(over base: RGB, amount: Double) -> RGB {
            RGB(
                red: amount * red + (1 - amount) * base.red,
                green: amount * green + (1 - amount) * base.green,
                blue: amount * blue + (1 - amount) * base.blue
            )
        }

        var color: NSColor {
            NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }
    }

    enum Variant: Hashable, Sendable {
        case light
        case dark
    }

    /// The Okabe–Ito hues the palette uses, plus the neutral it gives unchanged nodes.
    enum Hue {
        static let orange = RGB(hex: 0xE69F00)
        static let skyBlue = RGB(hex: 0x56B4E9)
        static let bluishGreen = RGB(hex: 0x009E73)
        static let yellow = RGB(hex: 0xF0E442)
        static let blue = RGB(hex: 0x0072B2)
        static let vermillion = RGB(hex: 0xD55E00)
        static let reddishPurple = RGB(hex: 0xCC79A7)
        /// A blue-gray for unchanged nodes and plain graphs.
        static let neutral = RGB(hex: 0x7F8FA0)
    }

    static let light = FlowPalette(variant: .light)
    static let dark = FlowPalette(variant: .dark)

    private static let white = RGB(hex: 0xFFFFFF)
    private static let black = RGB(hex: 0x000000)
    /// What dark fills are mixed over: a little lighter than the dark canvas, so nodes stand off it.
    private static let darkBase = RGB(hex: 0x262626)

    let variant: Variant

    /// The variant for an appearance: dark for any dark appearance, light otherwise.
    static func resolved(for appearance: NSAppearance?) -> FlowPalette {
        appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    /// A color that picks its variant each time AppKit draws it, for text and controls.
    static func dynamic(_ pick: @escaping @Sendable (FlowPalette) -> NSColor) -> NSColor {
        NSColor(name: nil) { appearance in pick(resolved(for: appearance)) }
    }

    /// The hue of a delta state; retained nodes are neutral.
    static func hue(for state: DeltaState) -> RGB {
        switch state {
        case .added: Hue.bluishGreen
        case .removed: Hue.vermillion
        case .modified: Hue.orange
        case .affected: Hue.reddishPurple
        case .retained: Hue.neutral
        }
    }

    /// The hue of a node of a plain graph, by kind: conditions in yellow, handlers in sky blue, the rest neutral.
    private static func hue(for kind: FlowNodeKind) -> RGB {
        switch kind {
        case .condition, .switchCase: Hue.yellow
        case .deferBlock, .catchBlock: Hue.skyBlue
        case .entry, .exit, .errorExit, .basicBlock: Hue.neutral
        }
    }

    /// Node label text.
    var label: NSColor {
        switch variant {
        case .light: RGB(hex: 0x1A1A1A).color
        case .dark: RGB(hex: 0xEDEDED).color
        }
    }

    /// A node's fill: its state's hue, or its kind's in a plain graph, as a light tint (or a dark one).
    func fill(for state: DeltaState?, kind: FlowNodeKind) -> NSColor {
        tint(state.map(Self.hue(for:)) ?? Self.hue(for: kind), amount: variant == .light ? 0.25 : 0.26)
    }

    /// The stronger tint of a half-filled node, visibly lighter or darker than its fill without color.
    func halfFill(for state: DeltaState) -> NSColor {
        tint(Self.hue(for: state), amount: variant == .light ? 0.70 : 0.50)
    }

    /// A node's outline, its affected ring and its legend swatch: the state's hue, deepened on light backgrounds and
    /// lightened on dark ones.
    func stroke(for state: DeltaState?) -> NSColor {
        stroke(Self.hue(for: state ?? .retained)).color
    }

    /// An edge's color: a changed edge's state, otherwise its kind.
    func edge(for state: DeltaState?, kind: FlowEdgeKind, isBackEdge: Bool) -> NSColor {
        switch state {
        case .added, .removed, .modified, .affected:
            return stroke(for: state)
        case .retained, nil:
            if kind == .dataDependency {
                return stroke(Hue.skyBlue).color
            }
            if isBackEdge {
                return stroke(Hue.blue).color
            }
            return (variant == .light ? RGB(hex: 0x6B6B6B) : RGB(hex: 0x9A9A9A)).color
        }
    }

    /// Text naming an entity change, as in the triage list: the state's hue at text contrast.
    func text(for kind: EntityChangeKind) -> NSColor {
        let hue: RGB = switch kind {
        case .added: Hue.bluishGreen
        case .removed: Hue.vermillion
        case .modified: Hue.orange
        case .moved, .renamed: Hue.blue
        case .unchanged: Hue.neutral
        }
        return text(hue).color
    }

    /// A badge's background; nil is a summary node's caption.
    func badgeFill(_ badge: FlowStateCue.Badge?) -> NSColor {
        switch badge {
        case .added: badgeFill(Self.hue(for: .added))
        case .removed: badgeFill(Self.hue(for: .removed))
        case .untested, .partlyTested: Hue.yellow.color
        case nil: badgeFill(Hue.neutral)
        }
    }

    /// A badge's text; nil is a summary node's caption.
    func badgeText(_ badge: FlowStateCue.Badge?) -> NSColor {
        switch badge {
        case .untested, .partlyTested: RGB(hex: 0x1A1A1A).color
        case .added, .removed, nil: variant == .light ? Self.white.color : RGB(hex: 0x111111).color
        }
    }

    private func tint(_ hue: RGB, amount: Double) -> NSColor {
        hue.mixed(over: variant == .light ? Self.white : Self.darkBase, amount: amount).color
    }

    private func stroke(_ hue: RGB) -> RGB {
        switch variant {
        case .light: hue.mixed(over: Self.black, amount: 0.72)
        case .dark: hue.mixed(over: Self.white, amount: 0.85)
        }
    }

    private func text(_ hue: RGB) -> RGB {
        switch variant {
        case .light: hue.mixed(over: Self.black, amount: 0.62)
        case .dark: hue.mixed(over: Self.white, amount: 0.70)
        }
    }

    private func badgeFill(_ hue: RGB) -> NSColor {
        (variant == .light ? text(hue) : stroke(hue)).color
    }
}

extension FlowPalette {
    /// The Snow Leopard header's gradient, top to bottom. Its labels use the system label colors.
    var headerGradient: [NSColor] {
        switch variant {
        case .light: [NSColor(calibratedWhite: 0.96, alpha: 1), NSColor(calibratedWhite: 0.79, alpha: 1)]
        case .dark: [RGB(hex: 0x3A3A3A).color, RGB(hex: 0x2A2A2A).color]
        }
    }

    /// The rule under the header.
    var headerRule: NSColor {
        variant == .light ? NSColor(calibratedWhite: 0.62, alpha: 1) : RGB(hex: 0x141414).color
    }

    /// The info bar's amber gradient, top to bottom.
    var infoBarGradient: [NSColor] {
        switch variant {
        case .light:
            [
                NSColor(calibratedRed: 1.00, green: 0.97, blue: 0.82, alpha: 1),
                NSColor(calibratedRed: 0.96, green: 0.90, blue: 0.66, alpha: 1)
            ]
        case .dark: [RGB(hex: 0x4A4022).color, RGB(hex: 0x3A3219).color]
        }
    }

    /// The rule under the info bar.
    var infoBarRule: NSColor {
        variant == .light ? NSColor(calibratedRed: 0.72, green: 0.64, blue: 0.40, alpha: 1) : RGB(hex: 0x1C180C).color
    }

    /// Small secondary text on the window background, such as the legend's names: quieter than a label, but at AA
    /// contrast where the system's secondary label color is not.
    var secondaryText: NSColor {
        variant == .light ? RGB(hex: 0x5C5C5C).color : RGB(hex: 0xA8A8A8).color
    }

    /// The source pane's title area, behind its secondary-label title.
    var sourceHeader: NSColor {
        variant == .light ? NSColor(calibratedWhite: 0.97, alpha: 1) : Self.darkBase.color
    }
}

/// The colors of a node outside a highlighted path or slice. A dimmed node is drawn in solid colors laid over the
/// canvas rather than faded, so the edges under it stay hidden, and its text keeps 3:1 contrast on its fill.
extension FlowPalette {
    /// How much of a dimmed node's own color shows over the canvas.
    static let dimmedAmount = 0.3
    /// The least contrast dimmed text keeps on its fill: WCAG's for large text and graphics.
    static let dimmedTextContrast = 3.0

    /// `color` laid over `canvas` at `amount`, opaque.
    static func dimmed(_ color: NSColor, over canvas: NSColor, amount: Double = dimmedAmount) -> NSColor {
        guard let rgb = RGB(color), let base = RGB(canvas) else { return color }
        return rgb.mixed(over: base, amount: amount).color
    }

    /// `text` laid over the first of its dimmed `fills` as far as it keeps `dimmedTextContrast` on every one, or nil
    /// when even `text` itself does not.
    static func dimmedText(_ text: NSColor, on fills: [NSColor]) -> NSColor? {
        guard let rgb = RGB(text), let base = fills.first.flatMap(RGB.init) else { return nil }
        for step in Int(dimmedAmount * 20) ... 20 {
            let candidate = rgb.mixed(over: base, amount: Double(step) / 20).color
            if fills.allSatisfy({ (contrast(candidate, $0) ?? 0) >= dimmedTextContrast }) {
                return candidate
            }
        }
        return nil
    }

    /// A dimmed fill and the text on it: the fill laid over `canvas` no further than leaves its text readable.
    static func dimmed(fill: NSColor, text: NSColor, over canvas: NSColor) -> (fill: NSColor, text: NSColor) {
        for step in Int(dimmedAmount * 20) ... 20 {
            let dimmedFill = dimmed(fill, over: canvas, amount: Double(step) / 20)
            if let dimmedText = dimmedText(text, on: [dimmedFill]) {
                return (dimmedFill, dimmedText)
            }
        }
        return (fill, text)
    }
}

extension FlowPalette {
    /// The WCAG contrast ratio of two opaque colors, from 1 to 21, or nil when either has no sRGB form.
    static func contrast(_ first: NSColor, _ second: NSColor) -> Double? {
        guard let firstLuminance = relativeLuminance(first), let secondLuminance = relativeLuminance(second) else {
            return nil
        }
        let luminances = [firstLuminance, secondLuminance].sorted()
        return (luminances[1] + 0.05) / (luminances[0] + 0.05)
    }

    /// The WCAG relative luminance of a color, after converting it to sRGB, or nil when it has no sRGB form (a pattern,
    /// say).
    static func relativeLuminance(_ color: NSColor) -> Double? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.039_28 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent)
            + 0.0722 * linear(srgb.blueComponent)
    }
}
