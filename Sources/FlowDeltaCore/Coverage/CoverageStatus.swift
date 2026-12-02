/// How much of a flow node's code the tests ran.
public enum CoverageStatus: String, Codable, CaseIterable, Sendable {
    /// Every instrumented line of the node ran fully.
    case covered
    /// Some of the node's code ran and some did not: a line ran and another did not, a line ran only in part, or a
    /// branch on a line that ran was never taken.
    case partiallyCovered
    /// None of the node's instrumented lines ran.
    case uncovered
    /// The coverage says nothing about the node: no coverage matches its file, the coverage is stale, or none of
    /// the node's lines is instrumented.
    case unknown
    /// The node holds no statement of its own: an entry, an exit, a builder-synthesized node, or a node without
    /// source ranges.
    case notApplicable

    /// Whether the status counts as an untested change: uncovered or partially covered.
    public var isUntested: Bool {
        self == .uncovered || self == .partiallyCovered
    }

    public var displayName: String {
        switch self {
        case .covered: "covered"
        case .partiallyCovered: "partially covered"
        case .uncovered: "uncovered"
        case .unknown: "unknown"
        case .notApplicable: "not applicable"
        }
    }
}

/// One file's coverage indexed by line, to find the status of the flow nodes in it.
///
/// A line ran fully when its hits are positive, it is not partial and every branch on it was taken. A line with
/// hits but an untaken branch, or without hits but a taken branch, ran partly. A line with only branch records
/// counts by its branches.
public struct CoverageLineIndex: Hashable, Sendable {
    private let executions: [Int: LineExecution]

    public init(_ file: FileCoverage) {
        var executions: [Int: LineExecution] = [:]
        for line in file.lines {
            executions[line.line] = executions[line.line].map { max($0, line.execution) } ?? line.execution
        }
        for (line, branches) in Dictionary(grouping: file.branches, by: \.line) {
            let taken = branches.count { ($0.taken ?? 0) > 0 }
            let branchExecution: LineExecution = taken == branches.count ? .full : taken > 0 ? .partial : .missed
            executions[line] = executions[line].map { Self.combine($0, branchExecution) } ?? branchExecution
        }
        self.executions = executions
    }

    /// The status of the target-side `node` from the instrumented lines its source ranges span. A range that ends
    /// at column 0 of a later line does not count that line.
    ///
    /// `nodes` are the other target-side nodes of the node's function. Lines of statements nested inside `node`,
    /// such as the branches of an `if` whose range spans them, count for those statements and not for `node`; the
    /// node's first line always counts.
    public func status(of node: FlowNode, within nodes: [FlowNode] = []) -> CoverageStatus {
        guard !node.isStructural, !node.sourceRanges.isEmpty else { return .notApplicable }
        var seen = Set<LineExecution>()
        for line in Self.ownLines(of: node, within: nodes) {
            if let execution = executions[line] {
                seen.insert(execution)
            }
        }
        switch seen {
        case []: return .unknown
        case [.full]: return .covered
        case [.missed]: return .uncovered
        default: return .partiallyCovered
        }
    }

    private static func ownLines(of node: FlowNode, within nodes: [FlowNode]) -> Set<Int> {
        var lines = Set(node.sourceRanges.flatMap(Self.lines(of:)))
        guard lines.count > 1 else { return lines }
        for other in nodes where other.id != node.id && !other.isStructural && !other.sourceRanges.isEmpty {
            let isNested = other.sourceRanges.allSatisfy { inner in
                node.sourceRanges.contains { outer in
                    outer.start <= inner.start && inner.end <= outer.end && outer.utf16Range != inner.utf16Range
                }
            }
            if isNested {
                lines.subtract(other.sourceRanges.flatMap(Self.lines(of:)))
            }
        }
        if let first = node.sourceRanges.map(\.start.line).min() {
            lines.insert(first)
        }
        return lines
    }

    private static func lines(of range: SourceRange) -> ClosedRange<Int> {
        let endsBeforeLastLine = range.end.utf16Column == 0 && range.end.line > range.start.line
        return range.start.line ... (endsBeforeLastLine ? range.end.line - 1 : range.end.line)
    }

    private static func combine(_ line: LineExecution, _ branches: LineExecution) -> LineExecution {
        switch (line, branches) {
        case (.full, .full): .full
        case (.missed, .missed): .missed
        default: .partial
        }
    }
}
