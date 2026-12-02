/// A plain-text table whose columns line up by terminal display width (see ``DisplayWidth``).
///
/// It renders a header row, a rule of dashes, then each section: an optional `▸ heading` line and its rows. Columns
/// are separated by two spaces, and every cell is padded to its column's width, the last column included.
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
        /// The cell's text after truncation, before padding.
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
    /// truncated to this width.
    public var maximumWidth: Int?
    /// The indices of the columns that give up width to fit `maximumWidth`, first to last.
    public var truncationOrder: [Int]

    public init(header: [String], sections: [Section], maximumWidth: Int? = nil, truncationOrder: [Int] = []) {
        self.header = header
        self.sections = sections
        self.maximumWidth = maximumWidth
        self.truncationOrder = truncationOrder
    }

    /// Each column's width in terminal columns: its widest cell or title, less any truncation.
    public var columnWidths: [Int] {
        var widths = header.map { DisplayWidth.columns(of: $0) }
        for row in sections.flatMap(\.rows) {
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
        let widths = columnWidths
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
