/// Reads lcov tracefiles: `SF` starts a source file, `DA` and `BRDA` record line and branch hits, and
/// `end_of_record` ends the file. lcov numbers lines from 1; the result numbers them from 0.
///
/// A `DA` record's optional third field is the line's checksum, which `lcov --checksum` writes and the result keeps
/// as `LineCoverage.checksum`; a fourth field, the end line lcov 2 may add, is skipped. Other uppercase records,
/// such as `TN`, `VER`, `FN`, `FNDA`, `FNF`, `FNH`, `LF`, `LH`, `BRF` and `BRH`, are skipped. Records for a line
/// below 1 are skipped, and a source file that appears more than once is merged.
///
/// `DA` and `BRDA` records count against `CoverageParseLimits.maximumEntries`, and the parse stops with
/// `CancellationError` when its task is cancelled.
public enum LCOVParser {
    public static func parse(_ text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        var reader = Reader(maximumEntries: limits.maximumEntries)
        var checkpoint = CoverageCancellationCheckpoint()
        for (number, line) in CoverageText.lines(text) {
            try checkpoint.check()
            guard !line.isEmpty else { continue }
            do throws(CoverageParseError.Reason) {
                try reader.read(line)
            } catch {
                throw CoverageParseError(reason: error, line: number, record: String(line))
            }
        }
        reader.finishFile()
        try Task.checkCancellation()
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
    /// The checksum lcov writes in a `DA` record for the source line `line`, given without its line feed: the MD5 of
    /// its bytes after the first carriage return is removed, in base64 without `=` padding, as Perl's
    /// `Digest::MD5::md5_base64` writes it.
    static func checksum(ofLine line: Substring.UTF8View) -> String {
        guard let carriageReturn = line.firstIndex(of: UInt8(ascii: "\r")) else { return MD5.base64Digest(line) }
        return MD5.base64Digest(Array(line[..<carriageReturn]) + line[line.index(after: carriageReturn)...])
    }

    /// The lines of `text` as lcov reads them to checksum, by 0-based line: the UTF-8 bytes between line feeds.
    static func checksumLines(of text: String) -> [Substring.UTF8View] {
        text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
    }
}
