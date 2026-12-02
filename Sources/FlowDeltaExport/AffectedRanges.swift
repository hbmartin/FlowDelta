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
/// Only target lines are listed: a removed node or function has none, though the scopes that include affected
/// nodes list the target statements its removal affects. Files are sorted by path, and a file without ranges is
/// left out.
public struct AffectedRanges: Codable, Hashable, Sendable {
    /// The schema version this build writes.
    public static let currentSchemaVersion = 1

    /// A file's ranges.
    public struct File: Codable, Hashable, Sendable {
        /// The file's path in the target revision, as the report names it.
        public let path: String
        public let ranges: [LineRange]

        public init(path: String, ranges: [LineRange]) {
            self.path = path
            self.ranges = ranges
        }
    }

    /// Lines `first` through `last`, 1-based and inclusive. It codes as the array `[first, last]`.
    public struct LineRange: Codable, Hashable, Sendable {
        public let first: Int
        public let last: Int

        public init(_ first: Int, _ last: Int) {
            precondition(first >= 1 && last >= first, "A line range is 1-based and not reversed")
            self.first = first
            self.last = last
        }

        public init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            let first = try container.decode(Int.self)
            let last = try container.decode(Int.self)
            guard first >= 1, last >= first, container.isAtEnd else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "A line range is [first, last] with 1 <= first <= last."
                ))
            }
            self.init(first, last)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(first)
            try container.encode(last)
        }
    }

    public let schemaVersion: Int
    /// The base revision, as the report names it.
    public let base: String
    /// The target revision, as the report names it.
    public let target: String
    public let scope: AffectedRangeScope
    public let files: [File]

    /// The ranges of `files`, with files of the same path combined, ranges sorted and merged, and empty files left
    /// out.
    public init(base: String, target: String, scope: AffectedRangeScope, files: [File]) {
        schemaVersion = Self.currentSchemaVersion
        self.base = base
        self.target = target
        self.scope = scope
        var linesByPath: [String: [ClosedRange<Int>]] = [:]
        for file in files {
            linesByPath[file.path, default: []].append(contentsOf: file.ranges.map { $0.first ... $0.last })
        }
        self.files = Self.files(from: linesByPath)
    }

    /// The `scope` lines of `report` once `noise` hides the changes it hides (`FlowNoiseFilter`).
    public init(report: RevisionFlowDeltaReport, scope: AffectedRangeScope, noise: FlowNoisePolicy = .showAll) {
        schemaVersion = Self.currentSchemaVersion
        base = report.base.value
        target = report.target.value
        self.scope = scope
        var linesByPath: [String: [ClosedRange<Int>]] = [:]
        for function in report.functionDeltas {
            guard let entity = function.entityChange.new else { continue }
            switch scope {
            case .functions:
                if function.isListedAsChanged(noise: noise) {
                    linesByPath[entity.path, default: []].append(entity.range.lines)
                }
            case .changed, .impact:
                let states: Set<DeltaState> = scope == .impact ? [.added, .modified, .affected] : [.added, .modified]
                let lines = FlowNoiseFilter.apply(noise, to: function).function.nodes
                    .filter { states.contains($0.state) }
                    .flatMap { $0.new?.sourceRanges.map(\.lines) ?? [] }
                linesByPath[entity.path, default: []].append(contentsOf: lines)
            }
        }
        files = Self.files(from: linesByPath)
    }

    /// The document as pretty-printed JSON with sorted keys, ending in a newline.
    public func json() throws -> String {
        try FlowDeltaReportExporter().encode(self)
    }

    private static func files(from linesByPath: [String: [ClosedRange<Int>]]) -> [File] {
        linesByPath.keys.sorted().compactMap { path in
            let ranges = merged(linesByPath[path] ?? []).map { LineRange($0.lowerBound, $0.upperBound) }
            return ranges.isEmpty ? nil : File(path: path, ranges: ranges)
        }
    }

    /// `ranges` sorted, with overlapping and adjacent ranges joined.
    private static func merged(_ ranges: [ClosedRange<Int>]) -> [ClosedRange<Int>] {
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
