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
        let lineHeight: CGFloat

        var text: String {
            lines.joined(separator: "\n")
        }

        var height: CGFloat {
            CGFloat(lines.count) * lineHeight
        }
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
    let lineHeight: CGFloat
    /// How many labels were measured or laid out rather than read from a cache.
    private(set) var measurementCount = 0
    private var sizes: [String: CGSize] = [:]
    private var layouts: [LayoutKey: LabelLayout] = [:]
    private let ctFont: CTFont

    init(font: NSFont = NSFont.systemFont(ofSize: 12, weight: .medium)) {
        self.font = font
        ctFont = font as CTFont
        lineHeight = (CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont)).rounded(.up)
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
            .map { width(of: String($0)) }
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
        store(size, for: label)
        return size
    }

    /// `label` laid out in a node `width` points wide: at most three lines, and when `height` is given, only as many
    /// as fit in it (at least one).
    func layout(_ label: String, width: CGFloat, height: CGFloat? = nil) -> LabelLayout {
        let fitting = height.map { Int((($0 - 2 * Self.fittingPadding) / lineHeight).rounded(.down)) }
        let maximumLines = max(1, min(Self.maximumLines, fitting ?? Self.maximumLines))
        let key = LayoutKey(label: label, width: width, maximumLines: maximumLines)
        if let layout = layouts[key] {
            return layout
        }
        measurementCount += 1
        let textWidth = max(1, width - 2 * Self.horizontalPadding)
        var lines = wrappedLines(label, width: textWidth)
        if lines.count > maximumLines {
            let tail = lines[(maximumLines - 1)...].joined(separator: " ")
            lines = Array(lines.prefix(maximumLines - 1)) + [truncated(tail, width: textWidth)]
        }
        let layout = LabelLayout(lines: lines.isEmpty ? [""] : lines, lineHeight: lineHeight)
        if layouts.count >= Self.cacheLimit {
            layouts.removeAll(keepingCapacity: true)
        }
        layouts[key] = layout
        return layout
    }

    /// The typographic width of one line of text.
    func width(of text: String) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line(text), nil, nil, nil))
    }

    private func store(_ size: CGSize, for label: String) {
        if sizes.count >= Self.cacheLimit {
            sizes.removeAll(keepingCapacity: true)
        }
        sizes[label] = size
    }

    private func line(_ text: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
    }

    /// The label's lines when wrapped at `width`: hard line breaks first, then word boundaries, then characters.
    private func wrappedLines(_ label: String, width: CGFloat) -> [String] {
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
