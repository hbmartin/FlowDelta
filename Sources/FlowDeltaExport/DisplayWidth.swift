import FlowDeltaCore

/// How many terminal columns text takes, measured per grapheme cluster, so text output lines up in a monospaced
/// terminal.
///
/// A cluster takes 0 columns when every scalar in it is a combining mark, a control or line separator, or an
/// invisible format character (zero width space and joiners, directional marks, embeddings and isolates, the word
/// joiner and invisible operators, the byte order mark, variation selectors and tag characters). Other format
/// characters, such as U+00AD SOFT HYPHEN or U+0600 ARABIC NUMBER SIGN, take a column.
///
/// An emoji cluster that ends in the text presentation selector U+FE0E takes 1 column. Otherwise a cluster takes 2
/// columns when it has emoji presentation (an emoji presentation scalar, or an emoji followed by U+FE0F) or when its
/// first visible scalar is East Asian Wide or Fullwidth. Every other cluster, including East Asian Ambiguous ones
/// such as "…", takes 1 column.
///
/// A terminal moves or acts on control characters rather than showing them, so text bound for one should escape
/// them first, as ``TextTable`` does.
///
/// FlowDeltaCore does the measuring, so the review view measures the explanation and path text it shows as the
/// exports do.
public enum DisplayWidth {
    /// The text a truncated string ends with.
    public static let ellipsis = TerminalText.ellipsis

    /// The columns `text` takes: the sum of its grapheme clusters' widths.
    public static func columns(of text: some StringProtocol) -> Int {
        TerminalText.columns(of: text)
    }

    /// The columns one grapheme cluster takes: 0, 1 or 2.
    public static func columns(of character: Character) -> Int {
        TerminalText.columns(of: character)
    }

    /// `text` cut to at most `width` columns and ended with "…", or `text` itself when it fits. Whole grapheme
    /// clusters are kept or dropped, so the result can be narrower than `width`.
    public static func truncate(_ text: String, toWidth width: Int) -> String {
        TerminalText.truncate(text, toWidth: width)
    }

    /// `text` followed by enough spaces to take `width` columns. Text at least that wide is returned unchanged.
    public static func pad(_ text: String, toWidth width: Int) -> String {
        TerminalText.pad(text, toWidth: width)
    }
}
