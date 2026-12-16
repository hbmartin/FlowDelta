import FlowDeltaCore
import Foundation
import XCTest

/// Follow-ups to the coverage review of #87 and #88: parses stop in a cancelled task whatever the text holds, coverage
/// decodes as its initializers build it, merged runs keep their disagreements, every supported producer's line
/// checksums read as fresh, and a root with a directory decides where the paths under it live.
final class PR88CoverageFollowupTests: XCTestCase {
    // MARK: Cancellation

    /// Text without records needs no parse, but the caller asked for one in a cancelled task, so it learns of the
    /// cancellation rather than of empty coverage.
    func testBlankTextDetectedInACancelledTaskThrows() async {
        for text in ["", "\n\n  \r\n", "\u{FEFF}", String(repeating: "\n", count: 10000)] {
            let (started, resume) = AsyncStream<Void>.makeStream()
            let task = Task { () throws -> CoverageData in
                for await _ in started {}
                return try CoverageFormat.parse(detecting: text)
            }
            task.cancel()
            resume.finish()
            do {
                let data = try await task.value
                XCTFail("The parse of \(text.prefix(8).debugDescription) finished in a cancelled task: \(data)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }

    func testDetectionReadsOnlyUpToTheFirstRecord() {
        XCTAssertEqual(CoverageFormat.detect("\u{FEFF}\n \r\n\tmode: set\nnot a record"), .goCoverProfile)
        XCTAssertEqual(CoverageFormat.detect("\n\nSF:a.swift\nmode: set"), .lcov)
        XCTAssertNil(CoverageFormat.detect("\n  \n"))
        XCTAssertNil(CoverageFormat.detect("\nnot a record\nSF:a.swift"))
        XCTAssertThrowsError(try CoverageFormat.parse(detecting: "\nnot a record\nSF:a.swift")) { error in
            XCTAssertEqual(error as? CoverageParseError, CoverageParseError(reason: .unrecognizedFormat, line: 1))
        }
    }
}
