/// Reads lcov tracefiles: `SF` starts a source file, `DA` and `BRDA` record line and branch hits, and
/// `end_of_record` ends the file. lcov numbers lines from 1; the result numbers them from 0.
///
/// A `DA` record's optional third field is the line's checksum, which `lcov --checksum` and coverage.py write and
/// the result keeps as `LineCoverage.checksum`; a fourth field, the end line lcov 2 may add, is skipped. Other
/// uppercase records, such as `TN`, `VER`, `FN`, `FNDA`, `FNF`, `FNH`, `LF`, `LH`, `BRF` and `BRH`, are skipped.
/// Records for a line below 1 are skipped, and a source file that appears more than once is merged.
///
/// `DA` and `BRDA` records count against `CoverageParseLimits.maximumEntries`, and the parse stops with
/// `CancellationError` when its task is cancelled, which it reports rather than a problem it then finds in the text.
public enum LCOVParser {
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
        var reader = Reader(maximumEntries: limits.maximumEntries)
        var iterator = lines.makeIterator()
        while case let (number, line)? = try checkpoint.nextLine(from: &iterator) {
            guard !line.isEmpty else { continue }
            do throws(CoverageParseError.Reason) {
                try reader.read(line)
            } catch {
                throw checkpoint.failure(CoverageParseError(reason: error, line: number, record: String(line)))
            }
        }
        reader.finishFile()
        try checkpoint.checkNow()
        return CoverageData(files: reader.files)
    }

    private struct Reader {
        let maximumEntries: Int
        var entries = 0
        var files: [FileCoverage] = []
        var path: String?
        var lines: [LineCoverage] = []
        var branches: [BranchCoverage] = []

        mutating func read(_ line: Substring) throws(CoverageParseError.Reason) {
            if line == "end_of_record" {
                finishFile()
                return
            }
            guard let colon = line.firstIndex(of: ":") else { throw .malformedRecord }
            let key = line[..<colon]
            let value = line[line.index(after: colon)...]
            switch key {
            case "SF":
                guard !value.isEmpty else { throw .malformedRecord }
                finishFile()
                path = String(value)
            case "DA":
                guard path != nil else { throw .recordOutsideFile }
                try countEntry()
                try readLine(value)
            case "BRDA":
                guard path != nil else { throw .recordOutsideFile }
                try countEntry()
                try readBranch(value)
            default:
                let isRecordType = key.utf8.allSatisfy { (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains($0) }
                guard !key.isEmpty, isRecordType else { throw .malformedRecord }
            }
        }

        private mutating func countEntry() throws(CoverageParseError.Reason) {
            entries += 1
            guard entries <= maximumEntries else { throw .entryLimitExceeded }
        }

        mutating func finishFile() {
            if let path {
                files.append(FileCoverage(path: path, lines: lines, branches: branches))
            }
            path = nil
            lines = []
            branches = []
        }

        /// `DA:<line>,<hits>[,<checksum>][,<end>]`, where lcov 2 writes an empty checksum before an end line.
        private mutating func readLine(_ value: Substring) throws(CoverageParseError.Reason) {
            let fields = value.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 2, let line = CoverageText.integer(fields[0]),
                  let hits = CoverageText.integer(fields[1])
            else { throw .malformedRecord }
            if line >= 1 {
                let checksum = fields.count > 2 ? String(fields[2]) : nil
                lines.append(LineCoverage(line: line - 1, hits: hits, checksum: checksum))
            }
        }

        /// `BRDA:<line>,<block>,<branch>,<taken>`, where `taken` is `-` for a construct that never ran. A branch
        /// expression that contains commas (lcov 2) is kept whole.
        private mutating func readBranch(_ value: Substring) throws(CoverageParseError.Reason) {
            let fields = value.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 4, let line = CoverageText.integer(fields[0]) else { throw .malformedRecord }
            let takenField = fields[fields.count - 1]
            let taken = CoverageText.integer(takenField)
            guard taken != nil || takenField == "-" else { throw .malformedRecord }
            if line >= 1 {
                branches.append(BranchCoverage(
                    line: line - 1,
                    block: String(fields[1]),
                    branch: fields[2 ..< fields.count - 1].joined(separator: ","),
                    taken: taken
                ))
            }
        }
    }
}

package extension LCOVParser {
    /// How a coverage tool turns a source line into the checksum of its `DA` record. Every convention hashes UTF-8
    /// bytes with MD5 and writes the digest in base64 without `=` padding, as Perl's `Digest::MD5::md5_base64` does;
    /// they differ in the bytes of the line they hash. A line is given as `checksumLines(of:)` splits text: the bytes
    /// between line feeds.
    enum LineChecksumConvention: CaseIterable, Sendable {
        /// lcov 2, and lcov 1.16 from gcov's text output: the line without its first carriage return, as `s/\r//`
        /// leaves it.
        case lcov
        /// lcov 1.16's geninfo when it reads gcov's intermediate format: it reads the source file and only `chomp`s
        /// each line, so a CRLF line keeps its carriage return.
        case lcovKeepingCarriageReturns
        /// coverage.py's lcov report: it reads CRLF and a lone CR as LF and each form feed as a space, splits the
        /// text with `str.splitlines()` and hashes each line's UTF-8 encoding. The line here is without a carriage
        /// return that ends it, and with each form feed as a space.
        ///
        /// A lone carriage return inside a line, and the other separators `splitlines()` breaks at (`\v`,
        /// `\u{1C}` to `\u{1E}`, U+0085, U+2028 and U+2029), start a new line for coverage.py, which numbers the
        /// lines after it differently. That numbering is not followed, so coverage.py's checksums of such a file
        /// read as stale.
        case coveragePy
    }

    /// The checksum a tool following `convention` writes in a `DA` record for the source line `line`, given without
    /// its line feed.
    static func checksum(ofLine line: Substring.UTF8View, convention: LineChecksumConvention = .lcov) -> String {
        let carriageReturn = UInt8(ascii: "\r")
        switch convention {
        case .lcov:
            guard let first = line.firstIndex(of: carriageReturn) else { return MD5.base64Digest(line) }
            return MD5.base64Digest(Array(line[..<first]) + line[line.index(after: first)...])
        case .lcovKeepingCarriageReturns:
            return MD5.base64Digest(line)
        case .coveragePy:
            let text = line.last == carriageReturn ? line.dropLast() : line[...]
            return MD5.base64Digest(text.map { $0 == formFeed ? UInt8(ascii: " ") : $0 })
        }
    }

    /// Whether `checksum` is the checksum some supported tool writes for the source line `line`, given without its
    /// line feed, by any of the `LineChecksumConvention`s.
    ///
    /// Checksums merged from several records are the distinct ones sorted and joined with commas, which base64 never
    /// writes, so each part must be one of these. Records of the line by tools that follow different conventions
    /// merge into checksums that all match it; a part recorded for another text matches no convention, and neither
    /// does an empty part.
    static func checksum(_ checksum: String, matchesLine line: Substring.UTF8View) -> Bool {
        Self.checksum(checksum, matchesLine: line) { Self.checksum(ofLine: line, convention: $0) }
    }

    /// Whether `checksum` matches the line whose checksum by each convention `digest` gives, as
    /// `checksum(_:matchesLine:)` decides. It asks `digest` for each convention's checksum at most once, and only when
    /// it needs it: lcov's first, which most checksums are, and another only for a part that is not lcov's of a line
    /// that holds a carriage return or a form feed, since the conventions differ only in those. Tests count what it
    /// asks for.
    static func checksum(
        _ checksum: String,
        matchesLine line: Substring.UTF8View,
        digest: (LineChecksumConvention) -> String
    ) -> Bool {
        let lcov = digest(.lcov)
        // Most checksums are one tool's, without a comma, and lcov's checksum of the line.
        if checksum == lcov {
            return true
        }
        var conventionsDiffer: Bool?
        var keepingCarriageReturns: String?
        var coveragePy: String?
        func known(_ convention: LineChecksumConvention, in cache: inout String?) -> String {
            if let cached = cache {
                return cached
            }
            let computed = digest(convention)
            cache = computed
            return computed
        }
        func matches(_ part: Substring) -> Bool {
            if part == lcov {
                return true
            }
            if conventionsDiffer == nil {
                conventionsDiffer = line.contains { $0 == UInt8(ascii: "\r") || $0 == formFeed }
            }
            return conventionsDiffer == true
                && (part == known(.lcovKeepingCarriageReturns, in: &keepingCarriageReturns)
                    || part == known(.coveragePy, in: &coveragePy))
        }
        return checksum.split(separator: ",", omittingEmptySubsequences: false).allSatisfy(matches)
    }

    /// The lines of `text` as lcov reads them to checksum, by 0-based line: the UTF-8 bytes between line feeds.
    static func checksumLines(of text: String) -> [Substring.UTF8View] {
        text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
    }

    private static let formFeed: UInt8 = 0x0C
}
