@testable import FlowDeltaCore
import Foundation
import XCTest

final class LoggingTests: XCTestCase {
    func testPrivateValuesAreRedactedAndNumbersArePublicByDefault() {
        let path = "Sources/App.swift"
        let count = 3
        let message: FlowDeltaLogMessage = "\(path) has \(count) nodes, \(path, privacy: .public), \(count, privacy: .private)"

        XCTAssertEqual(message.text, "<private> has 3 nodes, Sources/App.swift, <private>")
    }

    func testDoublesAndBoolsAreInterpolated() {
        let message: FlowDeltaLogMessage = "score \(0.5) enabled \(true) hidden \(false, privacy: .private)"

        XCTAssertEqual(message.text, "score 0.5 enabled true hidden <private>")
    }

    func testThresholdFiltersLevelsAndSkipsBuildingSuppressedMessages() {
        let lines = LockedLines()
        let logger = FlowDeltaLogger(subsystem: "s", category: "c", threshold: .notice) { lines.append($0) }
        var built = 0
        func message(_ text: String) -> FlowDeltaLogMessage {
            built += 1
            return FlowDeltaLogMessage(stringLiteral: text)
        }

        logger.debug(message("debug"))
        logger.info(message("info"))
        logger.notice(message("notice"))
        logger.error(message("error"))

        XCTAssertEqual(lines.values, ["[notice] s.c: notice", "[error] s.c: error"])
        XCTAssertEqual(built, 2)
    }

    func testOSLogLevelNamesMapToTheirOSLogLevels() {
        let lines = LockedLines()
        let logger = FlowDeltaLogger(subsystem: "s", category: "c", threshold: .debug) { lines.append($0) }

        logger.trace("trace")
        logger.warning("warning")
        logger.critical("critical")
        logger.fault("fault")

        XCTAssertEqual(
            lines.values,
            ["[debug] s.c: trace", "[error] s.c: warning", "[error] s.c: critical", "[error] s.c: fault"]
        )
    }

    func testDisabledLoggerWritesNothing() {
        let lines = LockedLines()
        let logger = FlowDeltaLogger(subsystem: "s", category: "c", threshold: nil) { lines.append($0) }

        logger.error("failure")

        XCTAssertEqual(lines.values, [])
    }

    func testEnvironmentValueSelectsLevel() {
        XCTAssertEqual(FlowDeltaLogLevel(environmentValue: "DEBUG"), .debug)
        XCTAssertEqual(FlowDeltaLogLevel(environmentValue: "info"), .info)
        XCTAssertEqual(FlowDeltaLogLevel(environmentValue: "notice"), .notice)
        XCTAssertEqual(FlowDeltaLogLevel(environmentValue: "error"), .error)
        XCTAssertNil(FlowDeltaLogLevel(environmentValue: "verbose"))
        XCTAssertNil(FlowDeltaLogLevel(environmentValue: nil))
        XCTAssertLessThan(FlowDeltaLogLevel.debug, .error)
    }

    func testDefaultLoggerReadsEnvironment() {
        let logger = FlowDeltaLogger(subsystem: "s", category: "c")

        XCTAssertEqual(logger.subsystem, "s")
        XCTAssertEqual(logger.category, "c")
        XCTAssertEqual(
            logger.threshold,
            FlowDeltaLogLevel(environmentValue: ProcessInfo.processInfo.environment["FLOWDELTA_LOG"])
        )
    }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var values: [String] {
        lock.withLock { stored }
    }

    func append(_ line: String) {
        lock.withLock { stored.append(line) }
    }
}
