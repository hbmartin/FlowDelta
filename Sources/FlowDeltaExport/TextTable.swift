/// A plain-text table whose columns line up by terminal display width (see ``DisplayWidth``).
///
/// It renders a header row, a rule of dashes, then each section: an optional `▸ heading` line and its rows. Columns
/// are separated by two spaces, and every cell is padded to its column's width, the last column included. Control
/// characters in titles, headings and cells are written as visible escapes before anything is measured, so text
/// from a report cannot move the cursor or send a terminal command.
public struct TextTable: Hashable, Sendable {
    /// A run of rows, optionally under a heading line.
    public struct Section: Hashable, Sendable {
        /// The line above the rows, or nil. A section without rows renders nothing, not even its heading.
        public var heading: String?
        /// Each row's cells, one per header column. Missing cells are empty, and extra cells are ignored.
        public var rows: [[String]]

        public init(heading: String? = nil, rows: [[String]]) {
            self.heading = heading
            self.rows = rows
        }
    }

    /// A body cell as ``TextTable/lines(decorating:)`` hands it to a decorator.
    public struct Cell: Hashable, Sendable {
        /// The index of the cell's section in ``TextTable/sections``.
        public let section: Int
        /// The index of the cell's row in its section.
        public let row: Int
        public let column: Int
        /// The cell's text after escaping and truncation, before padding.
        public let text: String
    }

    /// The narrowest a column is truncated to. A column that is already narrower keeps its width.
    public static let truncationFloor = 12

    private static let separator = "  "
    private static let headingPrefix = "▸ "

    /// The column titles. Their count is the table's column count.
    public var header: [String]
    public var sections: [Section]
    /// The widest a line may be, in terminal columns, or nil for no limit. The columns in `truncationOrder` give up
    /// width until the rows fit or each is down to `truncationFloor`, so a row can still be wider. A heading line is
    /// truncated to this width. Zero and negative widths mean no limit and are stored as nil.
    public var maximumWidth: Int? {
        didSet {
            if maximumWidth.map({ $0 <= 0 }) == true {
                maximumWidth = nil
            }
        }
    }

    /// The indices of the columns that give up width to fit `maximumWidth`, first to last.
    public var truncationOrder: [Int]

    public init(header: [String], sections: [Section], maximumWidth: Int? = nil, truncationOrder: [Int] = []) {
        self.header = header
        self.sections = sections
        self.maximumWidth = maximumWidth.flatMap { $0 > 0 ? $0 : nil }
        self.truncationOrder = truncationOrder
    }

    /// Each column's width in terminal columns: its widest escaped cell or title, less any truncation.
    public var columnWidths: [Int] {
        widths(header: escapedHeader, rows: escapedSections.flatMap(\.rows))
    }

    /// `text` with each control character (C0, DEL and C1), line or paragraph separator, and bidirectional
    /// formatting control written as a Swift-style escape such as `\u{1B}`. The bidirectional controls (the
    /// embeddings, overrides and isolates U+202A–U+202E and U+2066–U+2069, and the marks U+200E, U+200F and U+061C)
    /// could otherwise make a terminal show text in another order than it has. Text without them is returned
    /// unchanged.
    package static func escapingControlCharacters(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isEscaped) else { return text }
        var escaped = ""
        for scalar in text.unicodeScalars {
            if isEscaped(scalar) {
                escaped += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }

    private static func isEscaped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        case .format: isBidirectionalControl(scalar.value)
        default: false
        }
    }

    private static func isBidirectionalControl(_ value: UInt32) -> Bool {
        switch value {
        case 0x061C, 0x200E, 0x200F, 0x202A ... 0x202E, 0x2066 ... 0x2069: true
        default: false
        }
    }

    private var escapedHeader: [String] {
        header.map(Self.escapingControlCharacters)
    }

    private var escapedSections: [Section] {
        sections.map { section in
            Section(
                heading: section.heading.map(Self.escapingControlCharacters),
                rows: section.rows.map { $0.map(Self.escapingControlCharacters) }
            )
        }
    }

    private func widths(header: [String], rows: [[String]]) -> [Int] {
        var widths = header.map { DisplayWidth.columns(of: $0) }
        for row in rows {
            for (column, cell) in zip(widths.indices, row) {
                widths[column] = max(widths[column], DisplayWidth.columns(of: cell))
            }
        }
        guard let maximumWidth else { return widths }
        let separators = Self.separator.count * max(widths.count - 1, 0)
        var excess = widths.reduce(separators, +) - maximumWidth
        for column in truncationOrder where excess > 0 && widths.indices.contains(column) {
            let narrowed = max(min(widths[column], Self.truncationFloor), widths[column] - excess)
            excess -= widths[column] - narrowed
            widths[column] = narrowed
        }
        return widths
    }

    /// The table's lines, without line terminators. `decorate` returns what to write for a body cell, such as its
    /// text in a terminal color. The cell's padding follows that, so decoration never changes the layout.
    public func lines(decorating decorate: (Cell) -> String = { $0.text }) -> [String] {
        let header = escapedHeader
        let sections = escapedSections
        let widths = widths(header: header, rows: sections.flatMap(\.rows))
        let titles = widths.indices.map { column in
            DisplayWidth.pad(DisplayWidth.truncate(header[column], toWidth: widths[column]), toWidth: widths[column])
        }
        var lines = [
            titles.joined(separator: Self.separator),
            widths.map { String(repeating: "-", count: $0) }.joined(separator: Self.separator)
        ]
        for (sectionIndex, section) in sections.enumerated() where !section.rows.isEmpty {
            if let heading = section.heading {
                let line = Self.headingPrefix + heading
                lines.append(maximumWidth.map { DisplayWidth.truncate(line, toWidth: $0) } ?? line)
            }
            for (rowIndex, row) in section.rows.enumerated() {
                let cells = widths.indices.map { column in
                    let text = DisplayWidth.truncate(column < row.count ? row[column] : "", toWidth: widths[column])
                    let padding = widths[column] - DisplayWidth.columns(of: text)
                    let cell = Cell(section: sectionIndex, row: rowIndex, column: column, text: text)
                    return decorate(cell) + String(repeating: " ", count: max(padding, 0))
                }
                lines.append(cells.joined(separator: Self.separator))
            }
        }
        return lines
    }
}
