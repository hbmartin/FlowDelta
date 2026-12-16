import Foundation

/// A coverage file format FlowDelta reads.
public enum CoverageFormat: String, Codable, CaseIterable, Sendable {
    /// An lcov tracefile, as written by `llvm-cov export -format=lcov`, Istanbul, coverage.py and others.
    case lcov
    /// A Go coverage profile, as written by `go test -coverprofile`.
    case goCoverProfile = "coverprofile"

    /// The format `text` appears to be in, judged by its first record, or nil when it is neither.
    public static func detect(_ text: String) -> CoverageFormat? {
        let first = CoverageText.lines(text).first { !$0.text.isEmpty }?.text ?? ""
        if first.hasPrefix("mode:") {
            return .goCoverProfile
        }
        if ["TN:", "SF:", "VER:"].contains(where: first.hasPrefix) {
            return .lcov
        }
        return nil
    }

    /// Parses `text` in this format, within `limits`. Throws `CancellationError` when the task is cancelled.
    public func parse(_ text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        switch self {
        case .lcov: try LCOVParser.parse(text, limits: limits)
        case .goCoverProfile: try GoCoverProfileParser.parse(text, limits: limits)
        }
    }

    /// Parses `text` in the format it appears to be in, within `limits`. Text with no records, such as an empty
    /// file, holds no coverage.
    public static func parse(detecting text: String, limits: CoverageParseLimits = .default) throws -> CoverageData {
        if CoverageText.lines(text).allSatisfy(\.text.isEmpty) {
            return CoverageData(files: [])
        }
        guard let format = detect(text) else {
            throw CoverageParseError(reason: .unrecognizedFormat, line: 1)
        }
        return try format.parse(text, limits: limits)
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
    static let cancellationInterval = 4096
}

/// Checks for cancellation at its first call and then once every `CoverageParseLimits.cancellationInterval`
/// calls. A parser calls it for every line it reads, blank or not, and every line a Go block expands to, so it
/// stops promptly whatever the layout of its text.
struct CoverageCancellationCheckpoint {
    private var calls = 0

    mutating func check() throws {
        if calls.isMultiple(of: CoverageParseLimits.cancellationInterval) {
            try Task.checkCancellation()
        }
        calls &+= 1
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

/// Splits coverage text into lines, accepting `\n` and `\r\n` endings and a leading UTF-8 byte order mark.
enum CoverageText {
    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Each line with its 1-based number, without its line ending or surrounding whitespace.
    static func lines(_ text: String) -> [(number: Int, text: Substring)] {
        let bytes = text.utf8.starts(with: byteOrderMark) ? text.utf8.dropFirst(byteOrderMark.count) : text.utf8[...]
        return bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).enumerated().map {
            ($0.offset + 1, trimmed(Substring($0.element)))
        }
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
