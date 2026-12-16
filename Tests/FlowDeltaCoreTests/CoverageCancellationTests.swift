import FlowDeltaCore
import XCTest

/// A coverage parse checks for cancellation as it reads each line, blank or not, and while a Go profile's blocks
/// expand, so it stops promptly wherever cancellation finds it. The tests stand in for the task with one that is
/// cancelled from a chosen check on, or while a chosen line is read, and log the order in which a parse checks and
/// reads lines. They call the lcov and Go parsers directly, so what stops each is its own checks rather than those
/// of format detection.
final class CoverageCancellationTests: XCTestCase {
    /// A parse checks for cancellation before it reads a line, so a cancelled task stops it before it scans even
    /// its first line, however long that is. A blank line stands for one of any length: reading it means scanning
    /// and trimming all of it.
    func testAParseChecksForCancellationBeforeItReadsALine() {
        let texts: [(Parser, [Substring])] = [
            (.detecting, [""]),
            (.detecting, ["neither"]),
            (.detecting, ["mode: set", "a.go:1.1,1.9 1 1"]),
            (.lcov, ["", "SF:a.swift"]),
            (.goCoverProfile, ["", "mode: set"])
        ]
        for (parser, lines) in texts {
            let run = Run(parser, lines, cancelledFromCheck: 1)
            XCTAssertTrue(run.error is CancellationError, "\(parser) \(lines): \(String(describing: run.error))")
            XCTAssertEqual(run.log.events, [.check], "\(parser) read a line before it first checked for cancellation")
        }
    }

    /// A detecting parse in a cancelled task throws `CancellationError` for text that needs no parse: blank text,
    /// even one long line of whitespace, and text in no format it knows, which would otherwise be
    /// `unrecognizedFormat`.
    func testADetectingParseInACancelledTaskThrowsCancellationForBlankOrUnrecognizedText() async {
        let longBlankLine = String(repeating: " ", count: 1 << 20)
        let texts = [
            "",
            " \n\t\r\n",
            longBlankLine,
            "neither",
            "\n\nnot coverage\nSF:a.swift",
            longBlankLine + "\nneither"
        ]
        // Every outcome other than cancellation, gathered for one assertion.
        var outcomes: [String] = []
        for text in texts {
            let (started, resume) = AsyncStream<Void>.makeStream()
            let task = Task { () throws -> CoverageData in
                // Waits until cancelled, so the parse always runs in a cancelled task.
                for await _ in started {}
                return try CoverageFormat.parse(detecting: text)
            }
            task.cancel()
            resume.finish()
            do {
                let data = try await task.value
                outcomes.append("\(text.prefix(12).debugDescription) returned \(data)")
            } catch let error where !(error is CancellationError) {
                outcomes.append("\(text.prefix(12).debugDescription) threw \(error)")
            } catch {}
        }
        XCTAssertEqual(outcomes, [], "Parses in a cancelled task that did not throw CancellationError")
    }

    /// A parse that finds a problem in its text once its task is cancelled reports the cancellation instead, as it
    /// does rather than return coverage: the caller that cancelled it wants neither.
    func testACancelledParseReportsCancellationRatherThanAProblemInTheText() {
        let tight = CoverageParseLimits(maximumEntries: 5)
        let texts: [(Parser, [Substring], CoverageParseLimits, CoverageParseError.Reason)] = [
            (.goCoverProfile, ["mode: set", "a.go:1.1,10.2 1 1"], tight, .entryLimitExceeded),
            (.goCoverProfile, ["a.go:1.1,1.9 1 1"], .default, .missingMode),
            (.goCoverProfile, ["mode: set", "a.go:1.1 1 1"], .default, .malformedRecord),
            (.lcov, ["SF:a.swift"] + Array(repeating: "DA:1,1", count: 6), tight, .entryLimitExceeded),
            (.lcov, ["DA:1,1"], .default, .recordOutsideFile),
            (.detecting, ["", "neither"], .default, .unrecognizedFormat)
        ]
        for (parser, lines, limits, reason) in texts {
            let running = Run(parser, lines, limits: limits, cancelledFromCheck: .max)
            XCTAssertEqual((running.error as? CoverageParseError)?.reason, reason, "\(parser) \(lines)")
            // The first check sees the task running, and it is cancelled before the parse finds the problem.
            let cancelled = Run(parser, lines, limits: limits, cancelledFromCheck: 2)
            XCTAssertTrue(
                cancelled.error is CancellationError,
                "\(parser) \(lines): \(String(describing: cancelled.error))"
            )
        }
    }

    /// Cancellation that arrives during a long run of blank lines stops a parse at the next periodic check, inside
    /// the run, before it reads the records after it.
    func testAParseStopsWhenCancelledDuringARunOfBlankLines() {
        let interval = CoverageParseLimits.cancellationInterval
        let blanks = [Substring](repeating: "", count: 3 * interval)
        let texts: [(Parser, [Substring])] = [
            (.lcov, ["SF:a.swift"] + blanks + ["DA:1,1", "end_of_record"]),
            (.goCoverProfile, ["mode: set"] + blanks + ["a.go:1.1,1.9 1 1"]),
            (.detecting, blanks + ["SF:a.swift", "DA:1,1"])
        ]
        for (parser, lines) in texts {
            // The first check sees the task running and every later one sees it cancelled.
            let run = Run(parser, lines, cancelledFromCheck: 2)
            XCTAssertTrue(run.error is CancellationError, "\(parser): \(String(describing: run.error))")
            XCTAssertEqual(run.log.checks, 2, "\(parser)")
            XCTAssertLessThanOrEqual(run.log.linesRead, interval + 1, "\(parser) read on past a periodic check")
        }
    }

    /// Format detection checks for cancellation once it stops looking for the first record, so cancellation that
    /// arrives while it reads its last line, however long that line is, stops it there. Blank text throws
    /// `CancellationError` rather than return no coverage, and text whose first record detection has just read
    /// stops before it is parsed from the start, rather than read on to the next periodic check.
    func testDetectionChecksForCancellationOnceItStopsLooking() {
        let records = [Substring](repeating: "DA:1,1", count: 2 * CoverageParseLimits.cancellationInterval)
        let texts: [(lines: [Substring], lastRead: Int)] = [
            ([""], 1),
            (["", "", ""], 3),
            (["SF:a.swift"] + records + ["end_of_record"], 1),
            (["", "mode: set"] + records.map { _ in "a.go:1.1,1.9 1 1" }, 2)
        ]
        for (lines, lastRead) in texts {
            let run = Run(.detecting, lines, cancelledOnceRead: lastRead)
            let context = "\(lines.prefix(2))"
            XCTAssertTrue(run.error is CancellationError, "\(context): \(String(describing: run.result))")
            XCTAssertLessThanOrEqual(run.log.linesRead, lastRead + 1, "\(context) read on once cancelled")
        }
    }

    /// Cancellation that arrives once a Go profile is read, before its blocks expand, stops the parse at the check
    /// between the two, so no block expands.
    func testGoBlocksDoNotExpandOnceCancelled() {
        let lines: [Substring] = ["mode: set", "a.go:1.1,1000.2 1 1", "b.go:1.1,1000.2 1 0"]
        // The first check sees the task running and every later one sees it cancelled. A profile this short has no
        // periodic check after its first, so the second check is the first after the profile is read.
        let run = Run(.goCoverProfile, lines, cancelledFromCheck: 2)
        XCTAssertTrue(run.error is CancellationError, String(describing: run.error))
        XCTAssertEqual(run.log.linesRead, lines.count)
        XCTAssertLessThanOrEqual(run.steps, lines.count + 1, "A block expanded in a cancelled task")
    }

    /// Cancellation that arrives while a Go block expands stops the parse at the next periodic check, part way
    /// through the block.
    func testGoExpansionStopsWhenCancelledPartWayThrough() {
        let blockLines = 20 * CoverageParseLimits.cancellationInterval
        let lines: [Substring] = ["mode: set", "a.go:1.1,\(blockLines).2 1 1"]
        // The first two checks see the task running; the third, which comes once the block has started to expand,
        // sees it cancelled.
        let run = Run(.goCoverProfile, lines, cancelledFromCheck: 3)
        XCTAssertTrue(run.error is CancellationError, String(describing: run.error))
        XCTAssertEqual(run.log.linesRead, lines.count)
        XCTAssertGreaterThan(run.steps, lines.count + 1, "The block had not started to expand")
        XCTAssertLessThan(run.steps, lines.count + 1 + blockLines, "The block expanded to its end")
    }
}

/// The parsers a test runs: each format's own, and the one that detects the format.
private enum Parser {
    case lcov
    case goCoverProfile
    case detecting

    func parse(
        _ lines: LoggedLines,
        limits: CoverageParseLimits,
        checkpoint: inout CoverageCancellationCheckpoint
    ) throws -> CoverageData {
        switch self {
        case .lcov: try LCOVParser.parse(lines, limits: limits, checkpoint: &checkpoint)
        case .goCoverProfile: try GoCoverProfileParser.parse(lines, limits: limits, checkpoint: &checkpoint)
        case .detecting: try CoverageFormat.parse(detecting: lines, limits: limits, checkpoint: &checkpoint)
        }
    }
}

/// One parse of lines, in a task the test cancels at a chosen point.
private struct Run {
    let log = EventLog()
    let result: Result<CoverageData, any Error>
    /// The units of work the parse counted, as `CoverageCancellationCheckpoint.steps`.
    let steps: Int

    var error: (any Error)? {
        if case let .failure(error) = result {
            error
        } else {
            nil
        }
    }

    /// One parse of `lines`, in a task that is cancelled from its `cancelledFromCheck`th check for cancellation on.
    init(_ parser: Parser, _ lines: [Substring], limits: CoverageParseLimits = .default, cancelledFromCheck: Int) {
        self.init(parser, lines, limits: limits) { $0.checks >= cancelledFromCheck }
    }

    /// One parse of `lines`, in a task that is cancelled while the parse reads its `cancelledOnceRead`th line, so
    /// every check after that read sees it cancelled.
    init(_ parser: Parser, _ lines: [Substring], cancelledOnceRead linesRead: Int) {
        self.init(parser, lines, limits: .default) { $0.linesRead >= linesRead }
    }

    private init(
        _ parser: Parser,
        _ lines: [Substring],
        limits: CoverageParseLimits,
        isCancelled: @escaping (EventLog) -> Bool
    ) {
        let log = log
        var checkpoint = CoverageCancellationCheckpoint {
            log.events.append(.check)
            return isCancelled(log)
        }
        result = Result {
            try parser.parse(LoggedLines(lines: lines, log: log), limits: limits, checkpoint: &checkpoint)
        }
        steps = checkpoint.steps
    }
}

/// What a parse did: checked for cancellation, or read the line with a number.
private enum Event: Equatable {
    case check
    case read(Int)
}

/// The events of one parse, in order.
private final class EventLog {
    var events: [Event] = []

    var checks: Int {
        events.count { $0 == .check }
    }

    var linesRead: Int {
        events.count { $0 != .check }
    }
}

/// Lines that log each one read.
private struct LoggedLines: Sequence {
    let lines: [Substring]
    let log: EventLog

    func makeIterator() -> Iterator {
        Iterator(lines: lines, log: log)
    }

    struct Iterator: IteratorProtocol {
        let lines: [Substring]
        let log: EventLog
        var read = 0

        mutating func next() -> CoverageTextLine? {
            guard read < lines.count else { return nil }
            read += 1
            log.events.append(.read(read))
            return (read, lines[read - 1])
        }
    }
}
