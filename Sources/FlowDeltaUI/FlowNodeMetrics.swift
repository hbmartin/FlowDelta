import AppKit
import CoreText
import FlowDeltaCore

/// Sizes graph nodes to their labels and lays labels out in them.
///
/// A node is as wide as its widest label line plus padding, from 132 to 240 points, and as tall as its lines, from 40
/// to 120 points. A label wraps at word boundaries to at most three lines; text past the third line joins it, and the
/// third line ends in an ellipsis when that hides text. Results are cached by label (and width), per font.
@MainActor
final class FlowNodeMetrics {
    /// The layout of a label in a node: its lines, each fitting the node's text width.
    struct LabelLayout: Hashable {
        let lines: [String]
        /// The whole-point line height that node sizes are measured in.
        let lineHeight: CGFloat
        /// The font's own line height, which text layers draw lines at.
        let textLineHeight: CGFloat

        var text: String {
            lines.joined(separator: "\n")
        }

        /// The height the lines draw in.
        var height: CGFloat {
            CGFloat(lines.count) * textLineHeight
        }
    }

    private struct WrapKey: Hashable {
        let label: String
        let width: CGFloat
    }

    private struct LayoutKey: Hashable {
        let label: String
        let width: CGFloat
        let maximumLines: Int
    }

    static let shared = FlowNodeMetrics()
    static let minimumSize = CGSize(width: 132, height: 40)
    static let maximumSize = CGSize(width: 240, height: 120)
    static let maximumLines = 3
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 9
    /// The padding kept when fitting lines into a node whose height was not measured here.
    private static let fittingPadding: CGFloat = 4
    /// Each cache is emptied when it grows past this many entries.
    private static let cacheLimit = 4096

    let font: NSFont
    /// The font's line height rounded up to a whole point, for sizing nodes.
    let lineHeight: CGFloat
    /// The font's line height, as a text layer spaces its lines.
    let textLineHeight: CGFloat
    /// How many times a label was typeset into lines, rather than read from a cache.
    private(set) var typesetCount = 0
    /// How many single lines of text were measured.
    private(set) var lineMeasurementCount = 0
    private var sizes: [String: CGSize] = [:]
    /// Each label's lines at each node width, before any are cut for the node's height.
    private var wrapped: [WrapKey: [String]] = [:]
    /// The layouts that cut a label to fewer lines, by the number of lines kept.
    private var truncatedLayouts: [LayoutKey: LabelLayout] = [:]
    private let ctFont: CTFont

    init(font: NSFont = NSFont.systemFont(ofSize: 12, weight: .medium)) {
        self.font = font
        ctFont = font as CTFont
        textLineHeight = CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont)
        lineHeight = textLineHeight.rounded(.up)
    }

    /// The measured size of every node of a graph.
    func sizes(for graph: ControlFlowGraph) -> [StableID: CGSize] {
        Dictionary(graph.nodes.map { ($0.id, size(for: $0.label)) }, uniquingKeysWith: { first, _ in first })
    }

    /// The size a node needs to show `label`.
    func size(for label: String) -> CGSize {
        if let size = sizes[label] {
            return size
        }
        let natural = label.split(separator: "\n", omittingEmptySubsequences: false)
            .map { self.width(of: String($0)) }
            .max() ?? 0
        let width = clamp(
            (natural + 2 * Self.horizontalPadding).rounded(.up),
            Self.minimumSize.width,
            Self.maximumSize.width
        )
        let lines = layout(label, width: width).lines.count
        let height = clamp(
            (CGFloat(lines) * lineHeight + 2 * Self.verticalPadding).rounded(.up),
            Self.minimumSize.height,
            Self.maximumSize.height
        )
        let size = CGSize(width: width, height: height)
        Self.store(size, for: label, in: &sizes)
        return size
    }

    /// `label` laid out in a node `width` points wide: at most three lines, and when `height` is given, only as many
    /// as fit in it (at least one).
    ///
    /// A label is typeset once per width: a layout that keeps all of its lines is the same for any line limit, so only
    /// a layout that truncates is cached by its limit too.
    func layout(_ label: String, width: CGFloat, height: CGFloat? = nil) -> LabelLayout {
        let fitting = height.map { Int((($0 - 2 * Self.fittingPadding) / lineHeight).rounded(.down)) }
        let maximumLines = max(1, min(Self.maximumLines, fitting ?? Self.maximumLines))
        let textWidth = max(1, width - 2 * Self.horizontalPadding)
        let lines = wrappedLines(label, width: width, textWidth: textWidth)
        guard lines.count > maximumLines else {
            return LabelLayout(lines: lines, lineHeight: lineHeight, textLineHeight: textLineHeight)
        }
        let key = LayoutKey(label: label, width: width, maximumLines: maximumLines)
        if let layout = truncatedLayouts[key] {
            return layout
        }
        let tail = lines[(maximumLines - 1)...].joined(separator: " ")
        let layout = LabelLayout(
            lines: Array(lines.prefix(maximumLines - 1)) + [truncated(tail, width: textWidth)],
            lineHeight: lineHeight,
            textLineHeight: textLineHeight
        )
        Self.store(layout, for: key, in: &truncatedLayouts)
        return layout
    }

    /// The typographic width of one line of text.
    func width(of text: String) -> CGFloat {
        lineMeasurementCount += 1
        return CGFloat(CTLineGetTypographicBounds(line(text), nil, nil, nil))
    }

    private static func store<Key: Hashable, Value>(_ value: Value, for key: Key, in cache: inout [Key: Value]) {
        if cache.count >= cacheLimit {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = value
    }

    private func line(_ text: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
    }

    /// The label's lines in a node `width` wide, typeset once and then cached.
    private func wrappedLines(_ label: String, width: CGFloat, textWidth: CGFloat) -> [String] {
        let key = WrapKey(label: label, width: width)
        if let lines = wrapped[key] {
            return lines
        }
        typesetCount += 1
        let lines = typeset(label, width: textWidth)
        Self.store(lines, for: key, in: &wrapped)
        return lines
    }

    /// The label's lines when wrapped at `width`: hard line breaks first, then word boundaries, then characters.
    private func typeset(_ label: String, width: CGFloat) -> [String] {
        let utf16 = Array(label.utf16)
        let typesetter = CTTypesetterCreateWithAttributedString(
            NSAttributedString(string: label, attributes: [.font: font])
        )
        var lines: [String] = []
        var start = 0
        while start < utf16.count {
            let length = max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(width)))
            let piece = String(decoding: utf16[start ..< min(utf16.count, start + length)], as: UTF16.self)
            lines.append(piece.trimmingCharacters(in: .whitespacesAndNewlines))
            start += length
        }
        if label.hasSuffix("\n") || label.isEmpty {
            lines.append("")
        }
        return lines
    }

    /// `text` cut to fit `width` with a trailing ellipsis, or `text` itself when it fits.
    private func truncated(_ text: String, width: CGFloat) -> String {
        guard self.width(of: text) > width else { return text }
        let characters = Array(text)
        var low = 0
        var high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if self.width(of: String(characters[..<middle]) + "\u{2026}") <= width {
                low = middle
            } else {
                high = middle - 1
            }
        }
        let prefix = String(characters[..<low]).trimmingCharacters(in: .whitespaces)
        return prefix + "\u{2026}"
    }

    private func clamp(_ value: CGFloat, _ minimum: CGFloat, _ maximum: CGFloat) -> CGFloat {
        min(max(value, minimum), maximum)
    }
}
