import FlowDeltaCore
import Foundation

/// Which target lines an ``AffectedRanges`` document lists.
public enum AffectedRangeScope: String, Codable, CaseIterable, Sendable {
    /// The lines of added and modified nodes.
    case changed
    /// The changed lines and the lines of affected nodes, whose control or data context changed.
    case impact
    /// The whole declaration of each changed function, from its first line to its last.
    case functions
}

/// The target-revision lines a report's changes touch, per file, for a tool that limits its work to what changed,
/// such as CodeQL's diff-informed queries (see ``CodeQLExtensionExporter``).
///
/// Lines are 1-based and inclusive, as `[first, last]` pairs, sorted, with overlapping and adjacent ranges merged.
/// `[0, 0]` (``LineRange/wholeFile``) stands for a whole file, and is then the file's only range. Files are sorted
/// by path, and a file without ranges is left out. Only target lines are listed, so a deleted file is left out.
///
/// From a report (``init(report:scope:noise:additionalChangedPaths:)``), a file lists:
///
/// - The `scope` lines of each function with a flow delta. A function the report lists as changed but whose
///   `scope` lines are empty, such as one whose signature changed or whose statements were only removed, lists its
///   whole declaration instead.
/// - For every other declaration that was added, modified, moved or renamed, such as a type, an extension or a
///   top-level binding, the lines of its declaration that no declaration nested in it covers, and always its
///   first line.
/// - When the report has the file's unified diff, the target lines it adds or changes that no declaration covers,
///   such as module-level statements and imports. A deletion with nothing added in its place lists the target
///   line before it.
/// - A whole-file range when the file changed but none of the above names a line in it, such as a change to
///   Python module-level statements in a report without diffs, and for each of `additionalChangedPaths` the report
///   does not list.
///
/// A file whose changes the noise policy hides in full lists nothing: the policy says they do not change behavior.
public struct AffectedRanges: Codable, Hashable, Sendable {
    /// The schema version this build writes.
    public static let currentSchemaVersion = 1

    /// A file's ranges.
    public struct File: Codable, Hashable, Sendable {
        /// The file's path in the target revision, as the report names it.
        public let path: String
        /// The file's ranges, or only ``LineRange/wholeFile``.
        public let ranges: [LineRange]

        public init(path: String, ranges: [LineRange]) {
            self.path = path
            self.ranges = ranges
        }
    }

    /// Lines `first` through `last`, 1-based and inclusive, or `[0, 0]` for the whole file, as CodeQL's
    /// `restrictAlertsTo` reads it. It codes as the array `[first, last]`.
    public struct LineRange: Codable, Hashable, Sendable {
        /// The whole file: `[0, 0]`.
        public static let wholeFile = LineRange(0, 0)

        public let first: Int
        public let last: Int

        public init(_ first: Int, _ last: Int) {
            precondition(Self.isValid(first, last), "A line range is 1-based and not reversed, or [0, 0]")
            self.first = first
            self.last = last
        }

        /// Whether the range is ``wholeFile``.
        public var isWholeFile: Bool {
            first == 0
        }

        public init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            let first = try container.decode(Int.self)
            let last = try container.decode(Int.self)
            guard Self.isValid(first, last), container.isAtEnd else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "A line range is [first, last] with 1 <= first <= last, or [0, 0]."
                ))
            }
            self.init(first, last)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(first)
            try container.encode(last)
        }

        private static func isValid(_ first: Int, _ last: Int) -> Bool {
            (first == 0 && last == 0) || (first >= 1 && last >= first)
        }
    }

    public let schemaVersion: Int
    /// The base revision, as the report names it.
    public let base: String
    /// The target revision, as the report names it.
    public let target: String
    public let scope: AffectedRangeScope
    public let files: [File]

    /// The ranges of `files`, with files of the same path combined, ranges sorted and merged, a whole-file range
    /// standing alone, and empty files left out. A path is its bytes, so the files at two spellings of a path, with
    /// an accent composed two ways, stay apart.
    public init(base: String, target: String, scope: AffectedRangeScope, files: [File]) {
        var linesByPath: [ExactPath: [ClosedRange<Int>]] = [:]
        for file in files {
            linesByPath[ExactPath(file.path), default: []].append(contentsOf: file.ranges.map { $0.first ... $0.last })
        }
        self.init(base: base, target: target, scope: scope, linesByPath: linesByPath)
    }

    /// `linesByPath` as files in path order, where `0 ... 0` is a whole file.
    init(base: String, target: String, scope: AffectedRangeScope, linesByPath: [ExactPath: [ClosedRange<Int>]]) {
        schemaVersion = Self.currentSchemaVersion
        self.base = base
        self.target = target
        self.scope = scope
        files = linesByPath.keys.sorted().compactMap { path in
            let lines = linesByPath[path] ?? []
            let ranges = lines.contains(0 ... 0)
                ? [LineRange.wholeFile]
                : Self.merged(lines).map { LineRange($0.lowerBound, $0.upperBound) }
            return ranges.isEmpty ? nil : File(path: path.path, ranges: ranges)
        }
    }

    /// The document as pretty-printed JSON with sorted keys, ending in a newline.
    public func json() throws -> String {
        try FlowDeltaReportExporter().encode(self)
    }

    /// `ranges` sorted, with overlapping and adjacent ranges joined.
    static func merged(_ ranges: [ClosedRange<Int>]) -> [ClosedRange<Int>] {
        var result: [ClosedRange<Int>] = []
        for range in ranges.sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = result.last, range.lowerBound <= last.upperBound + 1 {
                result[result.count - 1] = last.lowerBound ... max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }
}
