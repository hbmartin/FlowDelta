@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// How call edges join concerns, by how each edge found its callee.
final class HeuristicConcernGrouperCallTests: XCTestCase {
    func testACallThroughAUniqueNameJoinsOnlyANewOrGoneCallee() throws {
        let modified = try analyzeMembers(panelCalling("widget", gauge: (old: gaugeSource(1), new: gaugeSource(2))))
        let added = try analyzeMembers(panelCalling("widget", gauge: (old: "struct Gauge {}", new: gaugeSource(2))))

        XCTAssertEqual(callEdges(in: modified, from: ["Panel.run"]), ["Panel.run -> Gauge.recompute name added"])
        XCTAssertEqual(modified.concerns?.count, 2, "a body-only callee found by name alone stays apart")
        XCTAssertEqual(callEdges(in: added, from: ["Panel.run"]), ["Panel.run -> Gauge.recompute name added"])
        XCTAssertEqual(added.concerns?.count, 1)
        XCTAssertEqual(added.concerns?.first?.links.first?.reason, .call)
    }

    func testACallThroughATypedReceiverJoinsInAnyState() throws {
        let report = try analyzeMembers(panelCalling("gauge", gauge: (old: gaugeSource(1), new: gaugeSource(2))))

        XCTAssertEqual(callEdges(in: report, from: ["Panel.run"]), ["Panel.run -> Gauge.recompute receiver added"])
        XCTAssertEqual(report.concerns?.count, 1)
        XCTAssertEqual(report.concerns?.first?.links.first?.reason, .call)
    }

    func testEdgesWithoutAResolutionOrFromAnIndexJoinInAnyState() throws {
        let report = try analyzeMembers(panelCalling("widget", gauge: (old: gaugeSource(1), new: gaugeSource(2))))
        let graph = try XCTUnwrap(report.callGraph)
        for resolution in [nil, CallResolution.index, .direct, .receiver] {
            let edges = graph.edges.map { edge in
                CallGraphEdge(caller: edge.caller, callee: edge.callee, state: edge.state, resolution: resolution)
            }
            let regrouped = try HeuristicConcernGrouper().regroupedConcerns(for: RevisionFlowDeltaReport(
                base: report.base,
                target: report.target,
                files: report.files,
                callGraph: CallGraph(nodes: graph.nodes, edges: edges),
                diagnostics: report.diagnostics,
                concerns: nil,
                concernTypeScopes: report.concernTypeScopes,
                concernScopeVersion: report.concernScopeVersion
            ))

            XCTAssertEqual(regrouped.count, 1, "\(resolution?.rawValue ?? "nil")")
            XCTAssertEqual(regrouped.first?.links.first?.reason, .call)
        }
    }

    // MARK: Support

    /// A `Panel.run` that starts calling `recompute()` on a variable, and a `Gauge` file that changes from `old` to
    /// `new`.
    private func panelCalling(_ variable: String, gauge: (old: String, new: String)) -> [MemberSource] {
        [
            (
                path: "Sources/App/Panel.swift",
                language: .swift,
                old: "struct Panel {\n    func run() -> Int {\n        return 1\n    }\n}\n",
                new: "struct Panel {\n    func run() -> Int {\n        return \(variable).recompute()\n    }\n}\n"
            ),
            (path: "Sources/App/Gauge.swift", language: .swift, old: gauge.old + "\n", new: gauge.new + "\n")
        ]
    }

    private func gaugeSource(_ value: Int) -> String {
        "struct Gauge {\n    func recompute() -> Int {\n        return \(value)\n    }\n}"
    }
}
