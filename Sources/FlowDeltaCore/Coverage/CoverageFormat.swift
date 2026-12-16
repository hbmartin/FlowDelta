import Foundation

/// A coverage file format FlowDelta reads.
public enum CoverageFormat: String, Codable, CaseIterable, Sendable {
    /// An lcov tracefile, as written by `llvm-cov export -format=lcov`, Istanbul, coverage.py and others.
    case lcov
    /// A Go coverage profile, as written by `go test -coverprofile`.
    case goCoverProfile = "coverprofile"

    /// The format `text` appears to be in, judged by its first record, or nil when it is neither. It reads no
    /// further than the first line that is not blank.
    public static func detect(_ text: String) -> CoverageFormat? {
        format(ofFirstRecord: CoverageText.lines(text).first { !$0.text.isEmpty }?.text ?? "")
    }

    /// The format whose files start with `record`, or nil.
    private static func format(ofFirstRecord record: Substring) -> CoverageFormat? {
        if record.hasPrefix("mode:") {
            return .goCoverProfile
        }
        if ["TN:", "SF:", "VER:"].contains(where: record.hasPrefix) {
            return .lcov
        }
        return nil
    }

    /// Parses `text` in this format, within `limits`. Throws `CancellationError` when the task is cancelled.
    public func parse(_ text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        var checkpoint = CoverageCancellationCheckpoint()
        return try parse(CoverageText.lines(text), limits: limits, checkpoint: &checkpoint)
    }

    /// Parses `lines` in this format, within `limits`, checking for cancellation at `checkpoint`.
    package func parse(
        _ lines: some Sequence<CoverageTextLine>,
        limits: CoverageParseLimits,
        checkpoint: inout CoverageCancellationCheckpoint
    ) throws -> CoverageData {
        switch self {
        case .lcov: try LCOVParser.parse(lines, limits: limits, checkpoint: &checkpoint)
        case .goCoverProfile: try GoCoverProfileParser.parse(lines, limits: limits, checkpoint: &checkpoint)
        }
    }

    /// Parses `text` in the format it appears to be in, within `limits`. Text with no records, such as an empty
    /// file, holds no coverage. Looking for the first record checks for cancellation as a parse does, before it reads
    /// each line, so a cancelled task throws `CancellationError` even for such text, without scanning any of it. It
    /// checks again when it stops looking, so cancellation that comes while it scans a long line stops it too.
    public static func parse(detecting text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        var checkpoint = CoverageCancellationCheckpoint()
        return try parse(detecting: CoverageText.lines(text), limits: limits, checkpoint: &checkpoint)
    }

    /// Parses `lines` in the format they appear to be in, as `parse(detecting:limits:)` does, checking for
    /// cancellation at `checkpoint`. It reads `lines` twice: up to the first record to detect their format, and then
    /// from the start to parse them, and one checkpoint counts both readings. It checks once more between the two,
    /// whatever the count, so cancellation that comes while it reads the last line it looks at stops it there.
    package static func parse(
        detecting lines: some Sequence<CoverageTextLine>,
        limits: CoverageParseLimits,
        checkpoint: inout CoverageCancellationCheckpoint
    ) throws -> CoverageData {
        var first: Substring?
        var iterator = lines.makeIterator()
        while case let (_, line)? = try checkpoint.nextLine(from: &iterator) {
            if !line.isEmpty {
                first = line
                break
            }
        }
        // The last line read may have been long, and cancellation may have come while it was read: stop now rather
        // than return no coverage, or parse the text from the start up to the next periodic check.
        try checkpoint.checkNow()
        guard let first else {
            return CoverageData(files: [])
        }
        guard let format = format(ofFirstRecord: first) else {
            throw checkpoint.failure(CoverageParseError(reason: .unrecognizedFormat, line: 1))
        }
        return try format.parse(lines, limits: limits, checkpoint: &checkpoint)
    }
}

/// How much coverage one parse may build. A Go block counts once for every line it spans, so a small damaged
/// profile can describe far more lines than its size suggests; the budget bounds them all together.
public struct CoverageParseLimits: Hashable, Sendable {
    /// The most line and branch entries a parse may produce, counting each line a Go block spans.
    public var maximumEntries: Int

    public init(maximumEntries: Int = 10_000_000) {
        self.maximumEntries = maximumEntries
    }

    public static let `default` = CoverageParseLimits()

    /// How many units of work a parser does between checks for cancellation.
    package static let cancellationInterval = 4096
}

/// Checks for cancellation at its first call and then once every `CoverageParseLimits.cancellationInterval`
/// calls. A parser calls it before every line it reads, blank or not, and every line a Go block expands to, so it
/// stops promptly whatever the layout of its text.
///
/// It asks the current task whether it is cancelled, unless it is made with another way to tell, as a test makes
/// one to cancel a parse at a chosen check.
package struct CoverageCancellationCheckpoint {
    private let isCancelled: () -> Bool
    /// The units of work counted so far: one for each call to `check()`.
    package private(set) var steps = 0

    package init(isCancelled: @escaping () -> Bool = { Task.isCancelled }) {
        self.isCancelled = isCancelled
    }

    /// Counts a unit of work, first checking for cancellation if it is the first unit or a whole interval after it.
    mutating func check() throws {
        if steps.isMultiple(of: CoverageParseLimits.cancellationInterval) {
            try checkNow()
        }
        steps &+= 1
    }

    /// Throws `CancellationError` if the task is cancelled, whatever the count.
    func checkNow() throws {
        if isCancelled() {
            throw CancellationError()
        }
    }

    /// `error`, or `CancellationError` if the task is cancelled. A cancelled parse reports its cancellation rather
    /// than a problem it finds in the text, as it does rather than return coverage: its caller wants neither.
    func failure(_ error: CoverageParseError) -> any Error {
        isCancelled() ? CancellationError() : error
    }

    /// The next of `lines`, counted as a unit of work like any other. Its check for cancellation comes before the
    /// line is read, so a cancelled parse stops without scanning another line, however long that line is.
    mutating func nextLine(from lines: inout some IteratorProtocol<CoverageTextLine>) throws -> CoverageTextLine? {
        try check()
        return lines.next()
    }
}

/// Why coverage text could not be read.
public struct CoverageParseError: Error, Hashable, Sendable, CustomStringConvertible {
    public enum Reason: String, Codable, CaseIterable, Sendable, Error {
        /// The text is neither an lcov tracefile nor a Go coverage profile.
        case unrecognizedFormat
        /// A Go coverage profile does not start with a `mode:` line.
        case missingMode
        /// An lcov record that belongs to a source file appears before any `SF:` record.
        case recordOutsideFile
        /// A record does not have the fields its type needs.
        case malformedRecord
        /// The coverage describes more lines and branches than `CoverageParseLimits.maximumEntries`.
        case entryLimitExceeded

        var displayName: String {
            switch self {
            case .unrecognizedFormat: "unrecognized coverage format"
            case .missingMode: "missing mode line"
            case .recordOutsideFile: "record outside a source file"
            case .malformedRecord: "malformed record"
            case .entryLimitExceeded: "more coverage entries than the limit"
            }
        }
    }

    public let reason: Reason
    /// The 1-based line of the coverage text the problem is on.
    public let line: Int?
    /// The offending record.
    public let record: String?
    /// The coverage file the text came from, when a provider read it from one.
    public let file: String?

    public init(reason: Reason, line: Int? = nil, record: String? = nil, file: String? = nil) {
        self.reason = reason
        self.line = line
        self.record = record
        self.file = file
    }

    /// The same error attributed to `file`.
    public func reading(_ file: String) -> CoverageParseError {
        CoverageParseError(reason: reason, line: line, record: record, file: file)
    }

    /// `file:line: reason: record`, leaving out the parts that are unknown.
    public var description: String {
        let location = [file, line.map(String.init)].compactMap(\.self).joined(separator: ":")
        return (location.isEmpty ? "" : location + ": ") + reason.displayName + (record.map { ": \($0)" } ?? "")
    }
}

/// Reads coverage from files on disk, each in a given format or the format it appears to be in, and merges them.
public struct CoverageFileProvider: CoverageProviding {
    public let files: [URL]
    /// The format every file is in, or nil to detect each file's format.
    public let format: CoverageFormat?

    public init(files: [URL], format: CoverageFormat? = nil) {
        self.files = files
        self.format = format
    }

    /// Every file's coverage merged, whatever `paths` asks for.
    public func coverage(for _: [String]) throws -> CoverageData {
        try CoverageData(files: files.flatMap { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            do {
                return try (format.map { try $0.parse(text) } ?? CoverageFormat.parse(detecting: text)).files
            } catch let error as CoverageParseError {
                throw error.reading(url.path)
            }
        })
    }
}

/// A line of coverage text, without its line ending or surrounding whitespace, and its 1-based number.
package typealias CoverageTextLine = (number: Int, text: Substring)

/// Splits coverage text into lines, accepting `\n` and `\r\n` endings and a leading UTF-8 byte order mark.
enum CoverageText {
    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Each line with its 1-based number, without its line ending or surrounding whitespace, found as it is read,
    /// so a text of many short lines costs no more memory than one line.
    static func lines(_ text: String) -> CoverageLines {
        let bytes = text.utf8.starts(with: byteOrderMark) ? text.utf8.dropFirst(byteOrderMark.count) : text.utf8[...]
        return CoverageLines(bytes: bytes)
    }

    /// `text` without leading or trailing whitespace.
    static func trimmed(_ text: Substring) -> Substring {
        let start = text.firstIndex { !$0.isWhitespace } ?? text.endIndex
        let end = text.lastIndex { !$0.isWhitespace }.map(text.index(after:)) ?? start
        return text[start ..< end]
    }

    /// The decimal integer `text` spells, with an optional leading `-` and no spaces. A number too large for
    /// `Int` saturates.
    static func integer(_ text: Substring) -> Int? {
        let digits = text.hasPrefix("-") ? text.dropFirst() : text
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) })
        else { return nil }
        return Int(text) ?? (text.hasPrefix("-") ? Int.min : Int.max)
    }
}

/// The lines of coverage text, read one at a time. A text ending in a line feed ends with an empty line, and an
/// empty text is one empty line.
struct CoverageLines: Sequence {
    let bytes: Substring.UTF8View

    func makeIterator() -> Iterator {
        Iterator(bytes: bytes, start: bytes.startIndex)
    }

    struct Iterator: IteratorProtocol {
        let bytes: Substring.UTF8View
        /// Where the next line starts, or nil after the last.
        var start: Substring.UTF8View.Index?
        var number = 0

        mutating func next() -> CoverageTextLine? {
            guard let lineStart = start else { return nil }
            let end = bytes[lineStart...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.endIndex
            start = end == bytes.endIndex ? nil : bytes.index(after: end)
            number += 1
            return (number, CoverageText.trimmed(Substring(bytes[lineStart ..< end])))
        }
    }
}
