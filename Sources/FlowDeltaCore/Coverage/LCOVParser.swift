/// Reads lcov tracefiles: `SF` starts a source file, `DA` and `BRDA` record line and branch hits, and
/// `end_of_record` ends the file. lcov numbers lines from 1; the result numbers them from 0.
///
/// Other uppercase records, such as `TN`, `VER`, `FN`, `FNDA`, `FNF`, `FNH`, `LF`, `LH`, `BRF` and `BRH`, are
/// skipped. Records for a line below 1 are skipped, and a source file that appears more than once is merged.
///
/// `DA` and `BRDA` records count against `CoverageParseLimits.maximumEntries`, and the parse stops with
/// `CancellationError` when its task is cancelled.
public enum LCOVParser {
    public static func parse(_ text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        var reader = Reader(maximumEntries: limits.maximumEntries)
        for (number, line) in CoverageText.lines(text) where !line.isEmpty {
            if number.isMultiple(of: CoverageParseLimits.cancellationInterval) {
                try Task.checkCancellation()
            }
            do throws(CoverageParseError.Reason) {
                try reader.read(line)
            } catch {
                throw CoverageParseError(reason: error, line: number, record: String(line))
            }
        }
        reader.finishFile()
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

        /// `DA:<line>,<hits>[,<checksum>]`.
        private mutating func readLine(_ value: Substring) throws(CoverageParseError.Reason) {
            let fields = value.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 2, let line = CoverageText.integer(fields[0]),
                  let hits = CoverageText.integer(fields[1])
            else { throw .malformedRecord }
            if line >= 1 {
                lines.append(LineCoverage(line: line - 1, hits: hits))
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
