/// A mark in a source gutter: how one line of a side of a changed file changed, or what the other side has between
/// two of its lines.
public struct FlowSourceMark: Codable, Hashable, Sendable {
    /// What a mark says about its line. Cases are in drawing order.
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// The line is new on this side; between lines, the other side has lines here that this side does not.
        case added
        /// The line is gone from the other side; between lines, this side lost lines here.
        case removed
        /// The line changed.
        case modified
        /// The line's text did not change, but a change elsewhere changes how it runs.
        case affected
        /// The line belongs to a changed node that no test ran, or ran only in part.
        case untested

        /// What the kind is called when marks are spoken.
        public var spokenName: String {
            rawValue
        }
    }

    public let kind: Kind
    /// The 0-based line. A mark between lines sits above this line, so at the end of the file it is the line count.
    public let line: Int
    /// Whether the mark sits between `line - 1` and `line` rather than on `line`.
    public let isBetweenLines: Bool

    public init(kind: Kind, line: Int, isBetweenLines: Bool = false) {
        precondition(line >= 0)
        self.kind = kind
        self.line = line
        self.isBetweenLines = isBetweenLines
    }

    /// Orders marks by line, a mark between lines before the marks on the line below it, then by kind.
    static func precedes(_ lhs: FlowSourceMark, _ rhs: FlowSourceMark) -> Bool {
        (lhs.line, lhs.isBetweenLines ? 0 : 1, lhs.kind.order) < (rhs.line, rhs.isBetweenLines ? 0 : 1, rhs.kind.order)
    }
}

/// The gutter marks of one side of a changed file, from three sources:
///
/// 1. **Hunks.** The file's `-U0` unified diff, read with `UnifiedDiffParser`. On the target side, a hunk's new lines
///    are added when it removes nothing and modified otherwise; a hunk that only removes lines is one `removed` mark
///    between the lines it was cut from. The base side reads the old lines the same way round: removed, modified,
///    or one `added` mark between lines. A diff that does not parse adds no marks. Hunks are text, so the noise
///    policy does not hide them.
/// 2. **Node states.** The nodes of the file's function deltas on this side, as `noise` shows them, mark the lines
///    their source ranges span with their state, as coverage counts lines (`CoverageLineIndex`): a line of a
///    statement nested in a node marks the nested statement, but a node's first line is always its own. A line a
///    hunk marks keeps the hunk's kind. Otherwise nodes that share a line combine: modified, or an added and a
///    removed node, mark it modified; then added, removed and affected, in that order.
/// 3. **Coverage.** On the target side, each line of an uncovered or partially covered node that `noise` shows as
///    added, modified or affected, counted the same way, is also marked `untested`. Every `FunctionCoverage` with a
///    function's ID counts, since node IDs tell apart functions that share one.
///
/// Marks past the end of the side's text are dropped. The result does not depend on the order of hunks or functions.
public struct FlowSourceMarks: Codable, Hashable, Sendable {
    /// The path of the side's file.
    public let path: String
    public let side: FlowExplainSide
    /// How many lines the side's text has. A final newline ends the last line rather than starting another, so
    /// "a\nb\n" has two lines, as "a\nb" does. A mark between lines at `lineCount` follows the last line.
    public let lineCount: Int
    /// Sorted by line, a mark between lines before the marks on the line below it, then by kind; without duplicates.
    public let marks: [FlowSourceMark]

    public init(path: String, side: FlowExplainSide, lineCount: Int, marks: [FlowSourceMark]) {
        self.path = path
        self.side = side
        self.lineCount = lineCount
        var unique = Set<FlowSourceMark>()
        self.marks = marks.filter { unique.insert($0).inserted }.sorted(by: FlowSourceMark.precedes)
    }

    /// The marks of `side` of `file`, or nil when the file has no such side. Pass the coverage of the report the
    /// file belongs to, and the noise policy the review shows.
    public init?(
        file: FileFlowDelta,
        side: FlowExplainSide,
        coverage: FlowCoverageReport? = nil,
        noise: FlowNoisePolicy = .showAll
    ) {
        guard let snapshot = side == .target ? file.comparison.new : file.comparison.old else { return nil }
        let lineCount = Self.lineCount(of: snapshot.text)
        var builder = FlowSourceMarkBuilder(side: side, lineCount: lineCount)
        builder.addHunks(of: file.comparison.unifiedDiff, path: snapshot.path)
        let coverageByID = side == .target ? Dictionary(grouping: coverage?.functions ?? [], by: \.id) : [:]
        for function in file.functionDeltas {
            let entity = side == .target ? function.entityChange.new : function.entityChange.old
            guard let entity, ExactPath.isSame(entity.path, as: snapshot.path) else { continue }
            let shown = noise == .showAll ? function : FlowNoiseFilter.apply(noise, to: function).function
            builder.addNodes(of: shown, coverage: coverageByID[function.id] ?? [])
        }
        self.init(path: snapshot.path, side: side, lineCount: lineCount, marks: builder.marks)
    }

    /// How many lines `text` has: one per newline, and one more for text after the last newline.
    static func lineCount(of text: String) -> Int {
        let newline = UInt8(ascii: "\n")
        let newlines = text.utf8.count { $0 == newline }
        let endsAtNewline = text.utf8.last.map { $0 == newline } ?? true
        return endsAtNewline ? newlines : newlines + 1
    }

    /// The marks on `line` and the mark between lines above it, in `marks` order.
    public func marks(onLine line: Int) -> [FlowSourceMark] {
        var low = 0
        var high = marks.count
        while low < high {
            let middle = (low + high) / 2
            if marks[middle].line < line {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return Array(marks[low...].prefix { $0.line == line })
    }

    /// The marks of `line` in words, such as "Line 3: lines removed above; modified, untested", or nil when it has
    /// none. Lines are 1-based here. At `lineCount`, it reads the marks after the last line, such as "End of file:
    /// lines removed".
    public func accessibilityText(forLine line: Int) -> String? {
        let lineMarks = marks(onLine: line)
        guard !lineMarks.isEmpty else { return nil }
        let between = lineMarks.filter(\.isBetweenLines).map(\.kind.spokenName)
        let onLine = lineMarks.filter { !$0.isBetweenLines }.map(\.kind.spokenName)
        guard line < lineCount else {
            return "End of file: " + between.map { "lines \($0)" }.joined(separator: "; ")
        }
        let parts = between.map { "lines \($0) above" } + (onLine.isEmpty ? [] : [onLine.joined(separator: ", ")])
        return "Line \(line + 1): " + parts.joined(separator: "; ")
    }
}

extension FlowSourceMark.Kind {
    /// The kind's place in `allCases`.
    var order: Int {
        switch self {
        case .added: 0
        case .removed: 1
        case .modified: 2
        case .affected: 3
        case .untested: 4
        }
    }
}

/// Collects a side's marks: hunk changes first, then node states on the lines hunks left, then untested lines.
private struct FlowSourceMarkBuilder {
    let side: FlowExplainSide
    let lineCount: Int
    private var hunkLines: [Int: FlowSourceMark.Kind] = [:]
    private var between: Set<FlowSourceMark> = []
    private var nodeKinds: [Int: Set<FlowSourceMark.Kind>] = [:]
    private var untestedLines: Set<Int> = []

    init(side: FlowExplainSide, lineCount: Int) {
        self.side = side
        self.lineCount = lineCount
    }

    var marks: [FlowSourceMark] {
        var result = Array(between)
        for line in Set(hunkLines.keys).union(nodeKinds.keys) {
            if let kind = hunkLines[line] ?? nodeKinds[line].flatMap(Self.combined) {
                result.append(FlowSourceMark(kind: kind, line: line))
            }
        }
        result += untestedLines.map { FlowSourceMark(kind: .untested, line: $0) }
        return result
    }

    // MARK: Hunks

    mutating func addHunks(of diff: String?, path: String) {
        guard let diff, let patches = try? UnifiedDiffParser().parse(diff) else { return }
        let hunks = side == .target
            ? UnifiedFilePatch.hunks(in: patches, oldPath: nil, newPath: path)
            : UnifiedFilePatch.hunks(in: patches, oldPath: path, newPath: nil)
        for hunk in hunks {
            let (own, other) = side == .target ? (hunk.newLines, hunk.oldLines) : (hunk.oldLines, hunk.newLines)
            if own.count >= 1 {
                let kind: FlowSourceMark.Kind = other.count < 1 ? (side == .target ? .added : .removed) : .modified
                let first = max(0, own.start - 1)
                for line in first ..< max(first, min(lineCount, own.start - 1 + own.count)) {
                    hunkLines[line] = kind
                }
            } else if other.count >= 1, own.start <= lineCount {
                // A span with no lines starts at the line before the cut, which is the 0-based line after it.
                let kind: FlowSourceMark.Kind = side == .target ? .removed : .added
                between.insert(FlowSourceMark(kind: kind, line: own.start, isBetweenLines: true))
            }
        }
    }

    // MARK: Nodes

    mutating func addNodes(of function: FunctionFlowDelta, coverage: [FunctionCoverage]) {
        let deltas = function.nodes.filter { delta in
            guard let node = side == .target ? delta.new : delta.old else { return false }
            return !node.isStructural && !node.sourceRanges.isEmpty
        }
        let nodes = deltas.compactMap { side == .target ? $0.new : $0.old }
        let ownLines = Self.ownLines(of: nodes)
        let untested = Set(coverage.flatMap(\.nodes).filter(\.status.isUntested).map(\.id))
        for (index, delta) in deltas.enumerated() {
            let lines = ownLines[index].filter { $0 < lineCount }
            if let kind = Self.kind(of: delta.state) {
                for line in lines {
                    nodeKinds[line, default: []].insert(kind)
                }
            }
            if untested.contains(delta.id), FlowStateCue.isChanged(delta.state) {
                untestedLines.formUnion(lines)
            }
        }
    }

    /// The lines each node counts as its own, as `FlowExplainLines.own(of:within:)` counts them. Only nodes that start
    /// within a node's lines can be nested in it, so each node is compared with those alone.
    static func ownLines(of nodes: [FlowNode]) -> [Set<Int>] {
        let spans = nodes.map { node in
            node.sourceRanges.map(FlowExplainLines.lines(of:)).reduce(into: (first: Int.max, last: Int.min)) {
                $0 = (min($0.first, $1.lowerBound), max($0.last, $1.upperBound))
            }
        }
        let order = nodes.indices.sorted { (spans[$0].first, $0) < (spans[$1].first, $1) }
        let firstLines = order.map { spans[$0].first }
        return nodes.indices.map { index in
            let span = spans[index]
            guard span.last > span.first else {
                return Set(nodes[index].sourceRanges.flatMap(FlowExplainLines.lines(of:)))
            }
            let lower = Self.firstIndex(in: firstLines) { $0 >= span.first }
            let upper = Self.firstIndex(in: firstLines) { $0 > span.last }
            return FlowExplainLines.own(of: nodes[index], within: order[lower ..< upper].map { nodes[$0] })
        }
    }

    /// The first index of sorted `values` whose value passes `isPast`, which turns true once and stays true.
    private static func firstIndex(in values: [Int], where isPast: (Int) -> Bool) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let middle = (low + high) / 2
            if isPast(values[middle]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }

    private static func kind(of state: DeltaState) -> FlowSourceMark.Kind? {
        switch state {
        case .added: .added
        case .removed: .removed
        case .modified: .modified
        case .affected: .affected
        case .retained: nil
        }
    }

    /// One change for the node kinds on a line.
    private static func combined(_ kinds: Set<FlowSourceMark.Kind>) -> FlowSourceMark.Kind? {
        if kinds.contains(.modified) || kinds.isSuperset(of: [.added, .removed]) {
            return .modified
        }
        return [.added, .removed, .affected].first(where: kinds.contains)
    }
}
