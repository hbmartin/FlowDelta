extension FlowExplainContext {
    /// The coverage of `node` (as the report holds it), or nil without a coverage report or a target side.
    ///
    /// A changed node takes the coverage report's status. Any other node takes its status from the coverage records
    /// when the explainer has them and they match the file, and is `unknown` otherwise. Untested lines come from the
    /// records alone. An `unknown` node gives the message of the report's diagnostic for its file as the reason.
    func coverage(of node: FlowNodeDelta) -> FlowExplainNodeCoverage? {
        guard let report = options.coverage, let target = node.new else { return nil }
        guard !target.isStructural, !target.sourceRanges.isEmpty else {
            return FlowExplainNodeCoverage(status: .notApplicable)
        }
        let path = targetPath
        let candidates = report.functions.filter { $0.id == function.id && $0.path == path }
        let exact = function.entityChange.entityID.flatMap { id in candidates.first { $0.entityID == id } }
        let listed = exact?.status(ofNode: node.id) ?? candidates.lazy
            .filter { $0.entityID == nil && $0.name == function.displayName }
            .compactMap { $0.status(ofNode: node.id) }.first
        guard let records = records(for: path, in: report) else {
            let status = listed ?? .unknown
            return FlowExplainNodeCoverage(status: status, reason: reason(for: status, path: path, in: report))
        }
        let index = CoverageLineIndex(records)
        let targetNodes = function.nodes.compactMap(\.new)
        let untested = FlowExplainLines.own(of: target, within: targetNodes).filter { line in
            index.status(of: FlowExplainLines.node(on: line)).isUntested
        }
        let status = listed ?? index.status(of: target, within: targetNodes)
        return FlowExplainNodeCoverage(
            status: status,
            untestedLines: untested.sorted(),
            reason: reason(for: status, path: path, in: report)
        )
    }

    /// The message of the report's first diagnostic for `path` when `status` is `unknown`, or nil.
    private func reason(for status: CoverageStatus, path: String, in report: FlowCoverageReport) -> String? {
        guard status == .unknown else { return nil }
        return report.diagnostics.first { $0.path == path }?.message
    }

    /// The records of every coverage path the report matched to `path`, merged, or nil without records or a match.
    private func records(for path: String, in report: FlowCoverageReport) -> FileCoverage? {
        guard let data = options.coverageData, let match = report.files.first(where: { $0.path == path }) else {
            return nil
        }
        let files = match.coveragePaths.compactMap(data.file(at:))
        guard let first = files.first else { return nil }
        return files.dropFirst().reduce(first) { $0.merging($1) }
    }
}

/// The lines a node's source ranges span, as coverage and location queries count them.
enum FlowExplainLines {
    /// The 0-based lines of `range`. A range that ends at column 0 of a later line does not count that line.
    static func lines(of range: SourceRange) -> ClosedRange<Int> {
        let endsBeforeLastLine = range.end.utf16Column == 0 && range.end.line > range.start.line
        return range.start.line ... (endsBeforeLastLine ? range.end.line - 1 : range.end.line)
    }

    /// The lines of `node` that count for it among `nodes`, as `CoverageLineIndex.status(of:within:)` counts them:
    /// lines of statements nested inside the node count for those statements, but the node's first line always
    /// counts for it.
    static func own(of node: FlowNode, within nodes: [FlowNode]) -> Set<Int> {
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

    /// A node that spans only `line`, so `CoverageLineIndex` reads that line's status as it reads a node's.
    static func node(on line: Int) -> FlowNode {
        let start = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: line, utf16Column: 0)
        let end = SourceLocation(utf8Offset: 1, utf16Offset: 1, line: line, utf16Column: 1)
        return FlowNode(
            id: StableID(rawValue: "explain-line"),
            kind: .basicBlock,
            label: "",
            sourceRanges: [SourceRange(start: start, end: end)],
            sourceOrder: 0
        )
    }
}
