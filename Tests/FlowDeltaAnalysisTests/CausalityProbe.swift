import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Analyzes one function before and after a change, and describes the causality of its delta.
enum CausalityProbe {
    /// The delta of the only function in `path` between `old` and `new`.
    static func function(
        _ old: String,
        _ new: String,
        path: String = "run.swift",
        language: SourceLanguage = .swift,
        limits: AnalysisLimits = .default
    ) throws -> FunctionFlowDelta {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: language, text: old),
                new: SourceSnapshot(path: path, revision: target, language: language, text: new)
            )
        ]), limits: limits)
        return try XCTUnwrap(report.functionDeltas.first)
    }

    /// Each affected node as `label [mechanisms]`, sorted; mechanisms are sorted and deduplicated.
    static func affected(_ function: FunctionFlowDelta) -> [String] {
        function.nodes.filter { $0.state == .affected }.map { node in
            let mechanisms = Set(node.causality.map { $0.mechanism?.rawValue ?? "none" }).sorted()
            return "\(label(of: node)) [\(mechanisms.joined(separator: ", "))]"
        }.sorted()
    }

    /// The node's label, from its new side when it has one, with whitespace collapsed.
    static func label(of node: FlowNodeDelta) -> String {
        let text = node.new?.label ?? node.old?.label ?? ""
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The node whose label (new side first) is `label`.
    static func node(_ label: String, in function: FunctionFlowDelta) throws -> FlowNodeDelta {
        try XCTUnwrap(function.nodes.first { self.label(of: $0) == label }, "no node labeled \(label)")
    }

    /// The labels of the triggers of `node`'s links, sorted.
    static func triggers(of node: FlowNodeDelta, in function: FunctionFlowDelta) -> [String] {
        let byID = Dictionary(uniqueKeysWithValues: function.nodes.map { ($0.id, $0) })
        return node.causality.compactMap { byID[$0.triggerID].map(label(of:)) }.sorted()
    }

    /// Fails when a structural node (entry, exit, join or other synthesized node) is affected.
    static func assertNoStructuralNodeIsAffected(
        _ function: FunctionFlowDelta,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let structural = function.nodes.filter { node in
            node.state == .affected && (node.old?.isStructural == true || node.new?.isStructural == true)
        }
        XCTAssertEqual(structural.map(label(of:)), [], file: file, line: line)
    }
}
