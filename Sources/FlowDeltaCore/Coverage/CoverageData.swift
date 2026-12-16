/// Supplies test coverage for a report's target revision, such as a parsed lcov tracefile or a coverage service.
public protocol CoverageProviding: Sendable {
    /// The coverage recorded for the target files at `paths` (repository-relative, sorted). A provider may return
    /// other files too; coverage paths are matched to `paths` afterward, so they need not be repository-relative.
    func coverage(for paths: [String]) throws -> CoverageData
}

/// Execution counts a coverage tool recorded, by the source path the tool wrote.
///
/// Coverage can say what source it was recorded for: the revision on the whole, a SHA-256 digest of each file's
/// text, and a checksum of each line's text. A coverage report treats a file whose stamps disagree with the target
/// as stale. Without stamps, the host decides whether the coverage describes the target.
public struct CoverageData: Codable, Hashable, Sendable {
    /// One entry per source path, sorted by path.
    public let files: [FileCoverage]
    /// The revision the coverage was recorded at, as FlowDelta names revisions: a full commit object ID, or
    /// `RevisionIdentity.index` or `RevisionIdentity.workingTree`. A coverage report treats every file as stale when
    /// it differs from the report's target. The index and the working tree change without a new name, so coverage
    /// recorded there should also carry each file's `sourceDigest`.
    ///
    /// Coverage merged from runs at different revisions names them all, sorted and joined with commas, which matches
    /// no revision. Nil when unknown, and never encoded then.
    public let revision: RevisionIdentity?

    /// Merges entries that share a path and sorts them by path.
    public init(files: [FileCoverage], revision: RevisionIdentity? = nil) {
        var byPath: [String: FileCoverage] = [:]
        for file in files {
            byPath[file.path] = byPath[file.path].map { $0.merging(file) } ?? file
        }
        self.files = byPath.values.sorted { $0.path < $1.path }
        self.revision = revision
    }

    /// Decodes as `init(files:revision:)` builds coverage, so entries that share a path merge and sort.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            files: container.decode([FileCoverage].self, forKey: .files),
            revision: container.decodeIfPresent(RevisionIdentity.self, forKey: .revision)
        )
    }

    /// The coverage recorded for the source at exactly `path`, if any.
    public func file(at path: String) -> FileCoverage? {
        files.first { $0.path == path }
    }

    /// Both sets of coverage combined, as if the runs that recorded them had run together: hits add up, and a line
    /// that ran fully in either run is fully covered.
    ///
    /// The result's revision is the one both sets name. When they name different revisions, it is the distinct
    /// revisions sorted and joined with commas, as digests and checksums merge, so it matches no target and a
    /// coverage report reads the result as stale rather than count one run's hits against another run's source.
    /// When either set's revision is unknown, so is the result's, and the host decides, as without a revision.
    /// Digests and checksums merge as `FileCoverage` and `LineCoverage` merge them.
    public func merging(_ other: CoverageData) -> CoverageData {
        var merged: RevisionIdentity?
        if let revision, let otherRevision = other.revision {
            merged = CoverageStamp.merged(revision.value, otherRevision.value).map(RevisionIdentity.init)
        }
        return CoverageData(files: files + other.files, revision: merged)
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
    /// The digest of the source text the coverage was recorded for, as `sourceDigest(of:)` computes it from the text
    /// a `SourceSnapshot` holds. A coverage report treats the file as stale when the target text has another digest.
    ///
    /// Coverage of one file with different digests, such as from two runs over different source, merges into the
    /// distinct digests sorted and joined with commas, which matches no text. Nil when unknown, and never encoded
    /// then.
    public let sourceDigest: String?

    /// Merges records that share a line (or a line, block and branch) and sorts them. An empty `sourceDigest` counts
    /// as none.
    public init(
        path: String,
        lines: [LineCoverage],
        branches: [BranchCoverage] = [],
        sourceDigest: String? = nil
    ) {
        self.path = path
        self.sourceDigest = sourceDigest?.isEmpty == false ? sourceDigest : nil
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

    /// Decodes as `init(path:lines:branches:sourceDigest:)` builds coverage, so records merge and sort.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            path: container.decode(String.self, forKey: .path),
            lines: container.decode([LineCoverage].self, forKey: .lines),
            branches: container.decode([BranchCoverage].self, forKey: .branches),
            sourceDigest: container.decodeIfPresent(String.self, forKey: .sourceDigest)
        )
    }

    /// The records of every file in `files` merged under `path`, with their digests merged as `merging(_:)` merges
    /// them.
    package init(path: String, merging files: [FileCoverage]) {
        self.init(
            path: path,
            lines: files.flatMap(\.lines),
            branches: files.flatMap(\.branches),
            sourceDigest: files.reduce(String?.none) { CoverageStamp.merged($0, $1.sourceDigest) }
        )
    }

    /// The lowercase hexadecimal SHA-256 of the UTF-8 encoding of `text`, the source text as a `SourceSnapshot`
    /// holds it. Hosts that stamp coverage with `sourceDigest` compute it with this, from the text the coverage was
    /// recorded for.
    public static func sourceDigest(of text: String) -> String {
        SHA256.hexDigest(of: text)
    }

    func merging(_ other: FileCoverage) -> FileCoverage {
        FileCoverage(path: path, merging: [self, other])
    }

    /// The first 0-based line whose `checksum` is none that a supported tool writes for that line of `text`, as
    /// `LineCoverage.checksum` lists them, or that `text` does not have; nil when every checksum agrees or no line
    /// has one. A coverage report checks this before applying coverage, and a host can check it to learn whether
    /// the coverage describes a text before it has a report.
    public func firstLineDifferingFromChecksums(in text: String) -> Int? {
        let checksummed = lines.filter { $0.checksum != nil }
        guard !checksummed.isEmpty else { return nil }
        let textLines = LCOVParser.checksumLines(of: text)
        return checksummed.first { line in
            guard let checksum = line.checksum, textLines.indices.contains(line.line) else { return true }
            return !LCOVParser.checksum(checksum, matchesLine: textLines[line.line])
        }?.line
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
    /// The checksum of the line's source text when the coverage was recorded, as a `DA` record of an lcov
    /// tracefile holds it: the MD5 of the line's UTF-8 bytes without its line feed, in base64 without `=` padding.
    /// Tools differ in the other bytes they hash: lcov 2 leaves out the line's first carriage return, lcov 1.16 can
    /// keep it, and coverage.py leaves out a carriage return that ends the line and reads each form feed as a space.
    /// A coverage report treats the file as stale when the checksum is none of these for the target line.
    ///
    /// Records of one line with different checksums merge into the distinct checksums sorted and joined with commas.
    /// The merged value matches a line when every checksum in it does, as when tools that hash the line differently
    /// recorded the same text, and is stale when any was recorded for another text. Nil when the tool recorded none,
    /// and never encoded then.
    public let checksum: String?

    /// An empty `checksum` counts as none.
    public init(line: Int, hits: Int, isPartial: Bool = false, checksum: String? = nil) {
        precondition(line >= 0)
        self.line = line
        self.hits = max(0, hits)
        self.isPartial = isPartial && hits > 0 ? true : nil
        self.checksum = checksum?.isEmpty == false ? checksum : nil
    }

    /// Decodes as `init(line:hits:isPartial:checksum:)` builds a record. A line below 0 is corrupt data.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            line: CoverageLineDecoding.line(in: container, forKey: .line),
            hits: container.decode(Int.self, forKey: .hits),
            isPartial: container.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false,
            checksum: container.decodeIfPresent(String.self, forKey: .checksum)
        )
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
            isPartial: max(execution, other.execution) == .partial,
            checksum: CoverageStamp.merged(checksum, other.checksum)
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

    /// Decodes as `init(line:block:branch:taken:)` builds a record. A line below 0 is corrupt data.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            line: CoverageLineDecoding.line(in: container, forKey: .line),
            block: container.decode(String.self, forKey: .block),
            branch: container.decode(String.self, forKey: .branch),
            taken: container.decodeIfPresent(Int.self, forKey: .taken)
        )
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

/// Reads the 0-based line of a coverage record.
private enum CoverageLineDecoding {
    /// The line at `key`, or a `DecodingError.dataCorrupted` when it is below 0, which the record's initializer
    /// refuses.
    static func line<Key: CodingKey>(in container: KeyedDecodingContainer<Key>, forKey key: Key) throws -> Int {
        let line = try container.decode(Int.self, forKey: key)
        guard line >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "Coverage lines are 0-based, so \(line) names no line."
            )
        }
        return line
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

/// What source coverage was recorded for, as a revision, a file digest or a line checksum names it.
enum CoverageStamp {
    /// Two stamps of the same source combined: the one given when they are equal or one is missing, or else the
    /// distinct stamps sorted and joined with commas. Neither revisions, digests nor checksums hold commas, so a
    /// combined revision or digest matches no source, a combined checksum matches a line only when each checksum in
    /// it does, and combining is the same in any order.
    static func merged(_ lhs: String?, _ rhs: String?) -> String? {
        guard let lhs, let rhs, lhs != rhs else { return lhs ?? rhs }
        let stamps = Set(lhs.split(separator: ",", omittingEmptySubsequences: false))
            .union(rhs.split(separator: ",", omittingEmptySubsequences: false))
        return stamps.map(String.init).sorted().joined(separator: ",")
    }

    /// The source digest of each coverage path that has one, merged across entries that repeat a path.
    static func digests(in coverage: CoverageData) -> [String: String] {
        Dictionary(
            coverage.files.compactMap { file in file.sourceDigest.map { (file.path, $0) } },
            uniquingKeysWith: { merged($0, $1) ?? $0 }
        )
    }
}
