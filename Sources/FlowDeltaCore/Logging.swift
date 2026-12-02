import Foundation

/// Privacy of an interpolated log value, spelled like OSLog's so the same call sites compile where OSLog is missing.
package struct FlowDeltaLogPrivacy: Equatable, Sendable {
    package static let `public` = FlowDeltaLogPrivacy(isPublic: true)
    package static let `private` = FlowDeltaLogPrivacy(isPublic: false)

    let isPublic: Bool
}

/// A log message built from string interpolation. Private values render as `<private>`, as OSLog redacts them.
package struct FlowDeltaLogMessage: ExpressibleByStringInterpolation, Sendable {
    package let text: String

    package init(stringLiteral value: String) {
        text = value
    }

    package init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.text
    }

    package struct StringInterpolation: StringInterpolationProtocol {
        var text = ""

        package init(literalCapacity: Int, interpolationCount _: Int) {
            text.reserveCapacity(literalCapacity)
        }

        package mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        /// Numbers are public by default, as in OSLog.
        package mutating func appendInterpolation(_ value: some BinaryInteger, privacy: FlowDeltaLogPrivacy = .public) {
            append(String(value), privacy: privacy)
        }

        package mutating func appendInterpolation(_ value: Double, privacy: FlowDeltaLogPrivacy = .public) {
            append(String(value), privacy: privacy)
        }

        package mutating func appendInterpolation(_ value: Bool, privacy: FlowDeltaLogPrivacy = .public) {
            append(String(value), privacy: privacy)
        }

        /// Other values are private by default, as in OSLog.
        package mutating func appendInterpolation(
            _ value: some CustomStringConvertible,
            privacy: FlowDeltaLogPrivacy = .private
        ) {
            append(value.description, privacy: privacy)
        }

        private mutating func append(_ rendered: String, privacy: FlowDeltaLogPrivacy) {
            text += privacy.isPublic ? rendered : "<private>"
        }
    }
}

/// The level of a log message; `FLOWDELTA_LOG` names the lowest level written.
package enum FlowDeltaLogLevel: Int, Comparable, Sendable {
    case debug
    case info
    case notice
    case error

    /// Reads `FLOWDELTA_LOG`; an absent or unknown value disables logging.
    package init?(environmentValue: String?) {
        switch environmentValue?.lowercased() {
        case "debug": self = .debug
        case "info": self = .info
        case "notice": self = .notice
        case "error": self = .error
        default: return nil
        }
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A minimal stand-in for `os.Logger` on platforms without OSLog. It writes to standard error only when
/// `FLOWDELTA_LOG` is set, and builds a message only when its level is written.
package struct FlowDeltaLogger: Sendable {
    package let subsystem: String
    package let category: String
    let threshold: FlowDeltaLogLevel?
    let sink: @Sendable (String) -> Void

    package init(subsystem: String, category: String) {
        self.init(
            subsystem: subsystem,
            category: category,
            threshold: FlowDeltaLogLevel(environmentValue: ProcessInfo.processInfo.environment["FLOWDELTA_LOG"]),
            sink: { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
        )
    }

    package init(
        subsystem: String,
        category: String,
        threshold: FlowDeltaLogLevel?,
        sink: @escaping @Sendable (String) -> Void
    ) {
        self.subsystem = subsystem
        self.category = category
        self.threshold = threshold
        self.sink = sink
    }

    package func debug(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.debug, message)
    }

    package func info(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.info, message)
    }

    package func notice(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.notice, message)
    }

    package func error(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.error, message)
    }

    /// Logs at debug level, as `os.Logger.trace` does.
    package func trace(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.debug, message)
    }

    /// Logs at error level, as `os.Logger.warning` does.
    package func warning(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.error, message)
    }

    /// Logs at error level; OSLog's critical and fault levels have no separate threshold here.
    package func critical(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.error, message)
    }

    /// Logs at error level; OSLog's critical and fault levels have no separate threshold here.
    package func fault(_ message: @autoclosure () -> FlowDeltaLogMessage) {
        log(.error, message)
    }

    private func log(_ level: FlowDeltaLogLevel, _ message: () -> FlowDeltaLogMessage) {
        guard let threshold, level >= threshold else {
            return
        }
        sink("[\(level)] \(subsystem).\(category): \(message().text)")
    }
}

#if !canImport(OSLog)
    package typealias Logger = FlowDeltaLogger
#endif
