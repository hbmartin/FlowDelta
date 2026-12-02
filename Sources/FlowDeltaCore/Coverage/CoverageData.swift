/// Supplies test coverage for a report's target revision, such as a parsed lcov tracefile or a coverage service.
public protocol CoverageProviding: Sendable {
    /// The coverage recorded for the target files at `paths` (repository-relative, sorted). A provider may return
    /// other files too; coverage paths are matched to `paths` afterward, so they need not be repository-relative.
    func coverage(for paths: [String]) throws -> CoverageData
}

/// Execution counts a coverage tool recorded, by the source path the tool wrote.
public struct CoverageData: Codable, Hashable, Sendable {
    /// One entry per source path, sorted by path.
    public let files: [FileCoverage]

    /// Merges entries that share a path and sorts them by path.
    public init(files: [FileCoverage]) {
        var byPath: [String: FileCoverage] = [:]
        for file in files {
            byPath[file.path] = byPath[file.path].map { $0.merging(file) } ?? file
        }
        self.files = byPath.values.sorted { $0.path < $1.path }
    }

    /// The coverage recorded for the source at exactly `path`, if any.
    public func file(at path: String) -> FileCoverage? {
        files.first { $0.path == path }
    }

    /// Both sets of coverage combined, as if the runs that recorded them had run together: hits add up, and a line
    /// that ran fully in either run is fully covered.
    public func merging(_ other: CoverageData) -> CoverageData {
        CoverageData(files: files + other.files)
    }
}

/// The coverage of one source file.
public struct FileCoverage: Codable, Hashable, Sendable {
    /// The source path as the coverage tool wrote it, which may be absolute or a Go import path.
    public let path: String
    /// One record per instrumented line, sorted by line. Lines without a record hold no executable code.
    public let lines: [LineCoverage]
    /// Branch records, sorted by line, block and branch.
    public let branches: [BranchCoverage]

    /// Merges records that share a line (or a line, block and branch) and sorts them.
    public init(path: String, lines: [LineCoverage], branches: [BranchCoverage] = []) {
        self.path = path
        var lineByNumber: [Int: LineCoverage] = [:]
        for line in lines {
            lineByNumber[line.line] = lineByNumber[line.line].map { $0.merging(line) } ?? line
        }
        self.lines = lineByNumber.values.sorted { $0.line < $1.line }
        var branchByKey: [BranchCoverage.Key: BranchCoverage] = [:]
        for branch in branches {
            branchByKey[branch.key] = branchByKey[branch.key].map { $0.merging(branch) } ?? branch
        }
        self.branches = branchByKey.values.sorted { $0.key < $1.key }
    }

    func merging(_ other: FileCoverage) -> FileCoverage {
        FileCoverage(path: path, lines: lines + other.lines, branches: branches + other.branches)
    }

    /// The largest line any record names, or nil without records.
    var lastRecordedLine: Int? {
        (lines.map(\.line) + branches.map(\.line)).max()
    }
}

/// How often one source line ran.
public struct LineCoverage: Codable, Hashable, Sendable {
    /// The 0-based line, as `SourceLocation.line` counts.
    public let line: Int
    /// How many times the line ran. A line in several Go blocks takes the largest block count.
    public let hits: Int
    /// True when some code on the line ran and some did not, as when a Go line starts a block that never ran.
    /// Nil otherwise, and never encoded then.
    public let isPartial: Bool?

    public init(line: Int, hits: Int, isPartial: Bool = false) {
        precondition(line >= 0)
        self.line = line
        self.hits = max(0, hits)
        self.isPartial = isPartial && hits > 0 ? true : nil
    }

    /// The line's state ignoring branch records.
    var execution: LineExecution {
        hits == 0 ? .missed : isPartial == true ? .partial : .full
    }

    func merging(_ other: LineCoverage) -> LineCoverage {
        let (sum, overflow) = hits.addingReportingOverflow(other.hits)
        return LineCoverage(
            line: line,
            hits: overflow ? Int.max : sum,
            isPartial: max(execution, other.execution) == .partial
        )
    }
}

/// How often one outcome of a branch on a line was taken, from an lcov `BRDA` record.
public struct BranchCoverage: Codable, Hashable, Sendable {
    /// The 0-based line.
    public let line: Int
    /// The tool's name for the branching construct on the line.
    public let block: String
    /// The tool's name for this outcome of the construct.
    public let branch: String
    /// How many times the outcome was taken, or nil when the construct never ran (lcov writes `-`).
    public let taken: Int?

    public init(line: Int, block: String, branch: String, taken: Int?) {
        precondition(line >= 0)
        self.line = line
        self.block = block
        self.branch = branch
        self.taken = taken.map { max(0, $0) }
    }

    struct Key: Hashable, Comparable {
        let line: Int
        let block: String
        let branch: String

        static func < (lhs: Key, rhs: Key) -> Bool {
            (lhs.line, lhs.block, lhs.branch) < (rhs.line, rhs.block, rhs.branch)
        }
    }

    var key: Key {
        Key(line: line, block: block, branch: branch)
    }

    func merging(_ other: BranchCoverage) -> BranchCoverage {
        guard let taken, let otherTaken = other.taken else { return taken == nil ? other : self }
        let (sum, overflow) = taken.addingReportingOverflow(otherTaken)
        return BranchCoverage(line: line, block: block, branch: branch, taken: overflow ? Int.max : sum)
    }
}

/// How much of a line ran, ordered so that combining two runs keeps the larger state.
enum LineExecution: Int, Comparable {
    case missed
    case partial
    case full

    static func < (lhs: LineExecution, rhs: LineExecution) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
