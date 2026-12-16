import FlowDeltaCore
import XCTest

/// lcov tracefiles and Go coverprofiles parse into 0-based line hits and branch records.
final class CoverageParserTests: XCTestCase {
    // MARK: lcov

    func testLCOVReadsLineHitsAndBranchesAsZeroBasedLines() throws {
        let data = try LCOVParser.parse("""
        SF:/repo/Sources/Calc.swift
        DA:1,3
        DA:2,0
        DA:4,1,abc123
        BRDA:4,0,0,2
        BRDA:4,0,1,-
        end_of_record
        """)
        let file = try XCTUnwrap(data.file(at: "/repo/Sources/Calc.swift"))
        XCTAssertEqual(file.lines, [
            LineCoverage(line: 0, hits: 3),
            LineCoverage(line: 1, hits: 0),
            LineCoverage(line: 3, hits: 1, checksum: "abc123")
        ])
        XCTAssertEqual(file.branches, [
            BranchCoverage(line: 3, block: "0", branch: "0", taken: 2),
            BranchCoverage(line: 3, block: "0", branch: "1", taken: nil)
        ])
    }

    func testLCOVKeepsTheChecksumFieldAndSkipsTheEndLine() throws {
        let data = try LCOVParser.parse("""
        SF:a.swift
        DA:1,1,Y2tS7dm8HuHXQkpaDD6Aew
        DA:2,0,
        DA:3,2,,4
        DA:5,1,df5ynNo+d779XvEdqpfxhQ,6
        end_of_record
        """)
        XCTAssertEqual(data.file(at: "a.swift")?.lines, [
            LineCoverage(line: 0, hits: 1, checksum: "Y2tS7dm8HuHXQkpaDD6Aew"),
            LineCoverage(line: 1, hits: 0),
            LineCoverage(line: 2, hits: 2),
            LineCoverage(line: 4, hits: 1, checksum: "df5ynNo+d779XvEdqpfxhQ")
        ])
        XCTAssertEqual(data.file(at: "a.swift")?.lines.map(\.checksum), [
            "Y2tS7dm8HuHXQkpaDD6Aew", nil, nil, "df5ynNo+d779XvEdqpfxhQ"
        ])
    }

    func testLCOVToleratesTestNamesFunctionsAndSummaries() throws {
        let data = try LCOVParser.parse("""
        TN:unit
        VER:2.0
        SF:a.js
        FN:1,total
        FNDA:4,total
        FNF:1
        FNH:1
        DA:1,4
        LF:1
        LH:1
        BRF:0
        BRH:0
        end_of_record

        """)
        XCTAssertEqual(data.files.map(\.path), ["a.js"])
        XCTAssertEqual(data.files.first?.lines, [LineCoverage(line: 0, hits: 4)])
    }

    func testLCOVMergesRepeatedSourceFilesBySummingHits() throws {
        let data = try LCOVParser.parse("""
        TN:first
        SF:a.ts
        DA:2,1
        DA:3,0
        BRDA:2,0,0,-
        end_of_record
        TN:second
        SF:a.ts
        DA:2,2
        DA:3,0
        DA:5,1
        BRDA:2,0,0,1
        BRDA:3,0,1,2
        end_of_record
        SF:a.ts
        BRDA:3,0,1,5
        """)
        XCTAssertEqual(data.files.count, 1)
        XCTAssertEqual(data.files.first?.lines, [
            LineCoverage(line: 1, hits: 3),
            LineCoverage(line: 2, hits: 0),
            LineCoverage(line: 4, hits: 1)
        ])
        XCTAssertEqual(data.files.first?.branches, [
            BranchCoverage(line: 1, block: "0", branch: "0", taken: 1),
            BranchCoverage(line: 2, block: "0", branch: "1", taken: 7)
        ])
    }

    func testLCOVFinishesTheLastFileWithoutEndOfRecordAndAcceptsCRLF() throws {
        let data = try LCOVParser.parse("SF:b.py\r\nDA:1,1\r\nSF:a.py\r\nDA:7,0")
        XCTAssertEqual(data.files.map(\.path), ["a.py", "b.py"])
        XCTAssertEqual(data.file(at: "a.py")?.lines, [LineCoverage(line: 6, hits: 0)])
        XCTAssertEqual(data.file(at: "b.py")?.lines, [LineCoverage(line: 0, hits: 1)])
    }

    func testLCOVSkipsLinesNumberedBelowOne() throws {
        let data = try LCOVParser.parse("SF:a.js\nDA:0,1\nBRDA:0,0,0,1\nDA:1,1\nend_of_record\n")
        XCTAssertEqual(data.file(at: "a.js")?.lines, [LineCoverage(line: 0, hits: 1)])
        XCTAssertEqual(data.file(at: "a.js")?.branches, [])
    }

    func testLCOVRejectsARecordOutsideASourceFile() {
        XCTAssertThrowsError(try LCOVParser.parse("TN:\nDA:1,1\n")) { error in
            XCTAssertEqual(
                error as? CoverageParseError,
                CoverageParseError(reason: .recordOutsideFile, line: 2, record: "DA:1,1")
            )
        }
    }

    func testLCOVRejectsMalformedCounts() {
        for record in ["DA:x,1", "DA:1", "BRDA:1,0,0", "BRDA:1,0,0,many", "SF:"] {
            XCTAssertThrowsError(try LCOVParser.parse("SF:a.js\n\(record)\nend_of_record\n"), record) { error in
                let parseError = error as? CoverageParseError
                XCTAssertEqual(parseError?.reason, .malformedRecord, record)
                XCTAssertEqual(parseError?.line, 2, record)
            }
        }
    }

    // MARK: Go coverprofile

    func testCoverProfileExpandsBlocksToZeroBasedLines() throws {
        let data = try GoCoverProfileParser.parse("""
        mode: set
        github.com/acme/calc/calc.go:3.14,5.2 2 1
        github.com/acme/calc/calc.go:7.2,7.10 1 0
        """)
        let file = try XCTUnwrap(data.file(at: "github.com/acme/calc/calc.go"))
        XCTAssertEqual(file.lines, [
            LineCoverage(line: 2, hits: 1),
            LineCoverage(line: 3, hits: 1),
            LineCoverage(line: 4, hits: 1),
            LineCoverage(line: 6, hits: 0)
        ])
        XCTAssertEqual(file.branches, [])
    }

    func testCoverProfileMarksALineInRanAndUnranBlocksPartial() throws {
        let data = try GoCoverProfileParser.parse("""
        mode: count
        p/a.go:2.20,4.12 2 5
        p/a.go:4.12,6.3 1 0
        p/a.go:6.3,8.2 1 2
        """)
        XCTAssertEqual(data.file(at: "p/a.go")?.lines, [
            LineCoverage(line: 1, hits: 5),
            LineCoverage(line: 2, hits: 5),
            LineCoverage(line: 3, hits: 5, isPartial: true),
            LineCoverage(line: 4, hits: 0),
            LineCoverage(line: 5, hits: 2, isPartial: true),
            LineCoverage(line: 6, hits: 2),
            LineCoverage(line: 7, hits: 2)
        ])
    }

    func testCoverProfileMergesDuplicateBlocksByMode() throws {
        let block = "p/a.go:1.1,1.9 1"
        let counted = try GoCoverProfileParser.parse("mode: atomic\n\(block) 2\n\(block) 3\n")
        XCTAssertEqual(counted.file(at: "p/a.go")?.lines, [LineCoverage(line: 0, hits: 5)])
        let set = try GoCoverProfileParser.parse("mode: set\n\(block) 1\n\(block) 0\nmode: set\n\(block) 1\n")
        XCTAssertEqual(set.file(at: "p/a.go")?.lines, [LineCoverage(line: 0, hits: 1)])
    }

    func testCoverProfileSkipsBlocksWithoutStatementsAndBlocksEndingAtColumnOne() throws {
        let data = try GoCoverProfileParser.parse("""
        mode: set
        p/a.go:1.1,2.1 1 1
        p/a.go:2.1,2.5 0 0
        """)
        XCTAssertEqual(data.file(at: "p/a.go")?.lines, [LineCoverage(line: 0, hits: 1)])
    }

    func testCoverProfileReadsPathsThatContainColons() throws {
        let data = try GoCoverProfileParser.parse("mode: set\nC:/src/p/a.go:3.1,3.9 1 1\n")
        XCTAssertEqual(data.files.map(\.path), ["C:/src/p/a.go"])
    }

    func testCoverProfileRequiresAModeLine() {
        XCTAssertThrowsError(try GoCoverProfileParser.parse("p/a.go:1.1,1.9 1 1\n")) { error in
            XCTAssertEqual(error as? CoverageParseError, CoverageParseError(reason: .missingMode, line: 1))
        }
    }

    func testCoverProfileRejectsMalformedBlocks() {
        for record in [
            "p/a.go 1 1",
            "p/a.go:1.1,1.9 1",
            "p/a.go:1.1-1.9 1 1",
            "p/a.go:3.1,1.9 1 1",
            "p/a.go:1.1,1.9 x 1"
        ] {
            XCTAssertThrowsError(try GoCoverProfileParser.parse("mode: set\n\(record)\n"), record) { error in
                XCTAssertEqual(
                    error as? CoverageParseError,
                    CoverageParseError(reason: .malformedRecord, line: 2, record: record),
                    record
                )
            }
        }
    }

    // MARK: Formats and merging

    func testFormatDetectionAndDispatch() throws {
        XCTAssertEqual(CoverageFormat.detect("\nTN:\nSF:a.js\n"), .lcov)
        XCTAssertEqual(CoverageFormat.detect("SF:a.js\n"), .lcov)
        XCTAssertEqual(CoverageFormat.detect("mode: set\n"), .goCoverProfile)
        XCTAssertNil(CoverageFormat.detect("{\"data\": []}"))
        XCTAssertEqual(
            try CoverageFormat.goCoverProfile.parse("mode: set\na.go:1.1,1.5 1 1\n"),
            try GoCoverProfileParser.parse("mode: set\na.go:1.1,1.5 1 1\n")
        )
        XCTAssertThrowsError(try CoverageFormat.parse(detecting: "<coverage/>")) { error in
            XCTAssertEqual((error as? CoverageParseError)?.reason, .unrecognizedFormat)
        }
    }

    func testCoverProfileRejectsBlocksSpanningTooManyLinesWithoutExpandingThem() {
        let record = "x.go:1.1,2000000000.5 1 1"
        let start = Date()
        XCTAssertThrowsError(try GoCoverProfileParser.parse("mode: set\n\(record)\n")) { error in
            XCTAssertEqual(
                error as? CoverageParseError,
                CoverageParseError(reason: .malformedRecord, line: 2, record: record)
            )
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertNoThrow(try GoCoverProfileParser.parse("mode: set\nx.go:1.1,100000.5 1 1\n"))
    }

    /// Each block may span up to `maximumBlockLines`, so the limit on entries bounds what all of them expand to. A
    /// block counts when it is first read, and the error names the record that passes the limit.
    func testCoverProfileBoundsTheLinesAllBlocksSpan() {
        let limits = CoverageParseLimits(maximumEntries: 1000)
        let twoBlocks = "mode: set\na.go:1.1,400.2 1 1\nb.go:1.1,400.2 1 0\n"
        XCTAssertEqual(try GoCoverProfileParser.parse(twoBlocks, limits: limits).files.count, 2)
        XCTAssertEqual(
            try GoCoverProfileParser.parse(twoBlocks + "a.go:1.1,400.2 1 1\n", limits: limits).files.count,
            2,
            "A repeated block merges without counting again"
        )
        XCTAssertThrowsError(try GoCoverProfileParser.parse(
            twoBlocks + "c.go:1.1,400.2 1 1\n",
            limits: limits
        )) { error in
            XCTAssertEqual(
                error as? CoverageParseError,
                CoverageParseError(reason: .entryLimitExceeded, line: 4, record: "c.go:1.1,400.2 1 1")
            )
        }

        // Thousands of blocks that each stay under the per-block limit stop at the default limit's count: the 101st
        // block of 99,999 lines passes 10,000,000, before any block expands.
        let records = (0 ..< 2000).map { "x\($0).go:1.1,99999.2 1 1" }.joined(separator: "\n")
        let start = Date()
        XCTAssertThrowsError(try GoCoverProfileParser.parse("mode: count\n" + records)) { error in
            XCTAssertEqual(
                error as? CoverageParseError,
                CoverageParseError(reason: .entryLimitExceeded, line: 102, record: "x100.go:1.1,99999.2 1 1")
            )
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testLCOVCountsLineAndBranchRecordsAgainstTheLimit() {
        let limits = CoverageParseLimits(maximumEntries: 3)
        let text = "SF:a.swift\nDA:1,1\nDA:2,0\nBRDA:2,0,0,1\nend_of_record\n"
        XCTAssertNoThrow(try LCOVParser.parse(text, limits: limits))
        XCTAssertThrowsError(try LCOVParser.parse(text + "SF:b.swift\nDA:1,1\n", limits: limits)) { error in
            XCTAssertEqual(
                error as? CoverageParseError,
                CoverageParseError(reason: .entryLimitExceeded, line: 7, record: "DA:1,1")
            )
        }
        XCTAssertThrowsError(try CoverageFormat.parse(detecting: text, limits: CoverageParseLimits(maximumEntries: 2)))
        XCTAssertEqual(
            CoverageParseError(reason: .entryLimitExceeded).description,
            "more coverage entries than the limit"
        )
    }

    /// A parse that runs in a cancelled task stops, so a host can abandon a long import.
    func testParsersStopWhenTheirTaskIsCancelled() async {
        let go = "mode: set\n" + (1 ... 10000).map { "a.go:\($0).1,\($0).9 1 1" }.joined(separator: "\n")
        let lcov = "SF:a.swift\n" + (1 ... 10000).map { "DA:\($0),1" }.joined(separator: "\n")
        for text in [go, lcov] {
            let (started, resume) = AsyncStream<Void>.makeStream()
            let task = Task { () throws -> CoverageData in
                // Waits until cancelled, so the parse always runs in a cancelled task.
                for await _ in started {}
                return try CoverageFormat.parse(detecting: text)
            }
            task.cancel()
            resume.finish()
            do {
                _ = try await task.value
                XCTFail("The parse finished in a cancelled task")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }

    /// The first check for cancellation comes before any work, and every line counts toward the next, blank or
    /// not: a short file stops, and so does one whose blank lines fall on every multiple of the check interval.
    func testParsersStopInACancelledTaskWhateverTheLayoutOfTheirText() async {
        let goRecords = (1 ... 10000).map { "a.go:\($0).1,\($0).9 1 1" }
        let lcovRecords = (1 ... 10000).map { "DA:\($0),1" }
        let texts = [
            "mode: set\na.go:1.1,1.9 1 1",
            "SF:a.swift\nDA:1,1",
            // Records on odd lines, so every multiple of the interval is a blank line.
            "mode: set\n\n" + goRecords.joined(separator: "\n\n"),
            "SF:a.swift\n\n" + lcovRecords.joined(separator: "\n\n")
        ]
        for text in texts {
            let (started, resume) = AsyncStream<Void>.makeStream()
            let task = Task { () throws -> CoverageData in
                for await _ in started {}
                return try CoverageFormat.parse(detecting: text)
            }
            task.cancel()
            resume.finish()
            do {
                let data = try await task.value
                XCTFail(
                    "The parse of \(text.prefix(20).debugDescription) finished in a cancelled task: \(data.files.count) files"
                )
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }

    /// Lines are read one at a time, so blank lines cost no memory of their own: a text of many blank lines and
    /// one record parses, numbers its lines as before, and stops in a cancelled task before reading them.
    func testBlankHeavyCoverageParsesAndNumbersItsLines() async throws {
        let blanks = String(repeating: "\n", count: 200_000)
        let lcov = blanks + "SF:a.swift\r\nDA:1,1\nend_of_record"
        XCTAssertEqual(CoverageFormat.detect(lcov), .lcov)
        XCTAssertEqual(
            try CoverageFormat.parse(detecting: lcov).file(at: "a.swift")?.lines,
            [LineCoverage(line: 0, hits: 1)]
        )
        XCTAssertThrowsError(try CoverageFormat.parse(detecting: blanks + "SF:a.swift\nDA:one,1\n")) { error in
            XCTAssertEqual((error as? CoverageParseError)?.line, 200_002, "Numbered past every blank line")
        }
        XCTAssertThrowsError(try CoverageFormat.parse(detecting: blanks + "neither")) { error in
            XCTAssertEqual((error as? CoverageParseError)?.reason, .unrecognizedFormat)
        }
        XCTAssertEqual(try CoverageFormat.parse(detecting: blanks), CoverageData(files: []))

        let (started, resume) = AsyncStream<Void>.makeStream()
        let task = Task { () throws -> CoverageData in
            for await _ in started {}
            return try CoverageFormat.parse(detecting: blanks + "mode: set\na.go:1.1,1.9 1 1\n")
        }
        task.cancel()
        resume.finish()
        do {
            _ = try await task.value
            XCTFail("Detecting the format finished in a cancelled task")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testEmptyAndWhitespaceOnlyCoverageIsEmpty() throws {
        for text in ["", "  \n\n\t\r\n", "\u{FEFF}", "\u{FEFF}\n  \n"] {
            XCTAssertEqual(try CoverageFormat.parse(detecting: text), CoverageData(files: []), text.debugDescription)
            XCTAssertEqual(try LCOVParser.parse(text), CoverageData(files: []), text.debugDescription)
            XCTAssertEqual(try GoCoverProfileParser.parse(text), CoverageData(files: []), text.debugDescription)
        }
    }

    func testParsersSkipAByteOrderMarkAndTrimEachLine() throws {
        let lcov = "\u{FEFF}  TN:\n  SF:a.js  \n\tDA:1,1 \r\n BRDA:1,0,0,- \nend_of_record  \n"
        XCTAssertEqual(CoverageFormat.detect(lcov), .lcov)
        let lcovData = try CoverageFormat.parse(detecting: lcov)
        XCTAssertEqual(lcovData.files.map(\.path), ["a.js"])
        XCTAssertEqual(lcovData.file(at: "a.js")?.lines, [LineCoverage(line: 0, hits: 1)])
        XCTAssertEqual(lcovData.file(at: "a.js")?.branches.map(\.taken), [nil])

        // Both blocks ran once: `set` mode keeps the larger count, any other mode would add them.
        let profile = "\u{FEFF} mode:  set \t\n p/a.go:1.1,1.9 1 1 \n\tp/a.go:1.1,1.9 1 1\r\n"
        XCTAssertEqual(CoverageFormat.detect(profile), .goCoverProfile)
        XCTAssertEqual(try CoverageFormat.parse(detecting: profile).file(at: "p/a.go")?.lines, [
            LineCoverage(line: 0, hits: 1)
        ])
    }

    func testMergingCombinesFilesLinesAndPartialStates() {
        let first = CoverageData(files: [
            FileCoverage(path: "a.go", lines: [
                LineCoverage(line: 0, hits: 1, isPartial: true),
                LineCoverage(line: 1, hits: 0),
                LineCoverage(line: 2, hits: 1, isPartial: true)
            ])
        ])
        let second = CoverageData(files: [
            FileCoverage(path: "a.go", lines: [
                LineCoverage(line: 0, hits: 2),
                LineCoverage(line: 1, hits: 0),
                LineCoverage(line: 2, hits: 0)
            ]),
            FileCoverage(path: "b.go", lines: [LineCoverage(line: 4, hits: 1)])
        ])
        let merged = first.merging(second)
        XCTAssertEqual(merged.files.map(\.path), ["a.go", "b.go"])
        XCTAssertEqual(merged.file(at: "a.go")?.lines, [
            LineCoverage(line: 0, hits: 3),
            LineCoverage(line: 1, hits: 0),
            LineCoverage(line: 2, hits: 1, isPartial: true)
        ])
        XCTAssertEqual(merged, second.merging(first))
    }

    func testCoverageDataRoundTripsThroughJSONWithoutEncodingFalsePartials() throws {
        let data = CoverageData(files: [
            FileCoverage(
                path: "a.js",
                lines: [LineCoverage(line: 0, hits: 1), LineCoverage(line: 1, hits: 1, isPartial: true)],
                branches: [BranchCoverage(line: 0, block: "0", branch: "1", taken: nil)]
            )
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try XCTUnwrap(String(data: encoder.encode(data), encoding: .utf8))
        XCTAssertEqual(json.components(separatedBy: "isPartial").count, 2)
        XCTAssertFalse(json.contains("taken"))
        XCTAssertEqual(try JSONDecoder().decode(CoverageData.self, from: Data(json.utf8)), data)
    }

    func testFileProviderReadsDetectsAndMergesFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowdelta-coverage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lcov = directory.appendingPathComponent("lcov.info")
        let profile = directory.appendingPathComponent("cover.out")
        let broken = directory.appendingPathComponent("broken.info")
        let empty = directory.appendingPathComponent("empty.info")
        try "".write(to: empty, atomically: true, encoding: .utf8)
        try "SF:a.js\nDA:1,1\nend_of_record\n".write(to: lcov, atomically: true, encoding: .utf8)
        try "mode: set\nb.go:2.1,2.9 1 0\n".write(to: profile, atomically: true, encoding: .utf8)
        try "SF:a.js\nDA:one,1\n".write(to: broken, atomically: true, encoding: .utf8)

        let data = try CoverageFileProvider(files: [profile, empty, lcov]).coverage(for: ["a.js"])
        XCTAssertEqual(data.files.map(\.path), ["a.js", "b.go"])
        XCTAssertThrowsError(try CoverageFileProvider(files: [profile], format: .lcov).coverage(for: [])) { error in
            XCTAssertEqual((error as? CoverageParseError)?.file, profile.path)
        }
        XCTAssertThrowsError(try CoverageFileProvider(files: [broken]).coverage(for: [])) { error in
            let parseError = error as? CoverageParseError
            XCTAssertEqual(parseError?.reason, .malformedRecord)
            XCTAssertEqual(parseError?.description, "\(broken.path):2: malformed record: DA:one,1")
        }
    }
}
