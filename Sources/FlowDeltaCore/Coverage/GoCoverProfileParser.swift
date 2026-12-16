/// Reads Go coverage profiles: a `mode:` line, then one `path:line.column,line.column statements count` record per
/// block. Go numbers lines from 1; the result numbers them from 0.
///
/// Each block with statements counts for every line it spans, except an end line it reaches only at column 1.
/// A line in several blocks is fully covered when every block ran, partially covered when some did, and uncovered
/// when none did; its hits are the largest block count. Repeated blocks merge as `go tool cover` merges them: by
/// adding counts, or in `set` mode by keeping the larger. Later `mode:` lines, as in concatenated profiles, are
/// skipped. A block that ends before it starts, or spans more than `maximumBlockLines` lines, is malformed.
///
/// The lines all blocks span count against `CoverageParseLimits.maximumEntries`: each block's lines count once, when
/// the parse first reads the block, so a profile that describes too many lines stops at the record that passes the
/// limit, before any block expands. The parse stops with `CancellationError` when its task is cancelled, which it
/// reports rather than a problem it then finds in the text.
public enum GoCoverProfileParser {
    /// The most lines one block may span. Go blocks cover a statement run within one function, so a longer block
    /// comes from a damaged profile, and expanding it line by line would exhaust memory.
    public static let maximumBlockLines = 100_000

    public static func parse(_ text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        var checkpoint = CoverageCancellationCheckpoint()
        return try parse(CoverageText.lines(text), limits: limits, checkpoint: &checkpoint)
    }

    /// Parses `lines`, checking for cancellation at `checkpoint`.
    package static func parse(
        _ lines: some Sequence<CoverageTextLine>,
        limits: CoverageParseLimits,
        checkpoint: inout CoverageCancellationCheckpoint
    ) throws -> CoverageData {
        var mode: Substring?
        var counts: [Block: Int] = [:]
        var entries = 0
        var iterator = lines.makeIterator()
        while case let (number, line)? = try checkpoint.nextLine(from: &iterator) {
            guard !line.isEmpty else { continue }
            if line.hasPrefix("mode:") {
                mode = mode ?? CoverageText.trimmed(line.dropFirst("mode:".count))
                continue
            }
            guard mode != nil else {
                throw checkpoint.failure(CoverageParseError(reason: .missingMode, line: number))
            }
            guard let (block, count) = record(line) else {
                throw checkpoint.failure(
                    CoverageParseError(reason: .malformedRecord, line: number, record: String(line))
                )
            }
            guard block.statements > 0 else { continue }
            if let earlier = counts[block] {
                counts[block] = mode == "set" ? max(earlier, count) : saturatingSum(earlier, count)
                continue
            }
            // Counted when the block is first read, so a damaged profile stops at its record, before any block
            // expands; a repeated block merges without counting again.
            entries += block.lines.count
            guard entries <= limits.maximumEntries else {
                throw checkpoint.failure(
                    CoverageParseError(reason: .entryLimitExceeded, line: number, record: String(line))
                )
            }
            counts[block] = count
        }
        // No block starts to expand in a cancelled task. Expansion carries on the count of lines read, so without
        // this check it could expand most of an interval's lines after the last periodic check saw the task running.
        try checkpoint.checkNow()
        var linesByPath: [String: [Int: LineCounts]] = [:]
        for (block, count) in counts {
            for line in block.lines {
                try checkpoint.check()
                linesByPath[block.path, default: [:]][line - 1, default: LineCounts()].add(count)
            }
        }
        try checkpoint.checkNow()
        return CoverageData(files: linesByPath.map { path, lines in
            FileCoverage(path: path, lines: lines.map { line, counts in
                LineCoverage(line: line, hits: counts.largest, isPartial: counts.ran && counts.missed)
            })
        })
    }

    private struct Block: Hashable {
        let path: String
        let startLine: Int
        let startColumn: Int
        let endLine: Int
        let endColumn: Int
        let statements: Int

        /// The 1-based lines the block counts for: every line it spans, except an end line it reaches only at
        /// column 1.
        var lines: ClosedRange<Int> {
            startLine ... (endColumn <= 1 && endLine > startLine ? endLine - 1 : endLine)
        }
    }

    private struct LineCounts {
        var largest = 0
        var ran = false
        var missed = false

        mutating func add(_ count: Int) {
            largest = max(largest, count)
            ran = ran || count > 0
            missed = missed || count == 0
        }
    }

    /// `path:startLine.startColumn,endLine.endColumn statements count`, split from the right so a path may hold
    /// colons or spaces.
    private static func record(_ line: Substring) -> (Block, Int)? {
        guard let countSpace = line.lastIndex(of: " ") else { return nil }
        let head = line[..<countSpace]
        guard let statementsSpace = head.lastIndex(of: " "),
              let count = CoverageText.integer(line[line.index(after: countSpace)...]),
              let statements = CoverageText.integer(head[head.index(after: statementsSpace)...]),
              count >= 0, statements >= 0
        else { return nil }
        let location = head[..<statementsSpace]
        guard let colon = location.lastIndex(of: ":") else { return nil }
        let ends = location[location.index(after: colon)...].split(separator: ",", omittingEmptySubsequences: false)
        guard ends.count == 2, let start = position(ends[0]), let end = position(ends[1]),
              start.line >= 1, (start.line, start.column) <= (end.line, end.column),
              end.line - start.line < maximumBlockLines
        else { return nil }
        let path = String(location[..<colon])
        guard !path.isEmpty else { return nil }
        let block = Block(
            path: path,
            startLine: start.line,
            startColumn: start.column,
            endLine: end.line,
            endColumn: end.column,
            statements: statements
        )
        return (block, count)
    }

    private static func position(_ text: Substring) -> (line: Int, column: Int)? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let line = CoverageText.integer(parts[0]), let column = CoverageText.integer(parts[1])
        else { return nil }
        return (line, column)
    }

    private static func saturatingSum(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }
}
