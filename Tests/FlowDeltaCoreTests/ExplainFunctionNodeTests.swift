import FlowDeltaCore
import XCTest

/// A caller that already holds a function delta, such as the review view, explains one of its nodes without a search
/// of the report, so two functions that share node IDs never make the node ambiguous.
final class ExplainFunctionNodeTests: XCTestCase {
    private func deltaID(_ name: String) -> StableID {
        ExplainFixture.deltaID(name)
    }

    func testANodeOfTheGivenFunctionIsExplainedAsAQueryWouldExplainIt() throws {
        let report = ExplainFixture.report()
        let explainer = FlowExplainer(report: report, options: FlowExplainOptions(noise: .hideCosmetic))
        let file = try XCTUnwrap(report.files.first)
        let function = try XCTUnwrap(file.functionDeltas.first { $0.id.rawValue == "shippingTotal.function" })

        for id in [deltaID("x"), ExplainFixture.graphID("old", "x"), ExplainFixture.graphID("new", "x")] {
            let explanation = try explainer.explain(node: id, in: function, of: file)
            XCTAssertEqual(explanation, try explainer.explain(.node(id: id)), "\(id)")
        }
    }

    func testNodesSharedWithAnotherFunctionAreNotAmbiguous() throws {
        let function = ExplainFixture.shippingTotal
        // A distinct ID, so the explanation shows which of the two functions it came from.
        let copy = FunctionFlowDelta(
            id: StableID(rawValue: "\(function.id.rawValue).copy"),
            entityChange: function.entityChange,
            editScript: nil,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph,
            nodes: function.nodes,
            edges: function.edges
        )
        let file = FileFlowDelta(
            comparison: FileComparison(old: nil, new: SourceSnapshot(
                path: function.path, revision: RevisionIdentity("head"), language: .swift, text: ""
            )),
            entityChanges: [function.entityChange],
            functionDeltas: [function, copy]
        )
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            files: [file]
        )
        let explainer = FlowExplainer(report: report)
        XCTAssertThrowsError(try explainer.explain(.node(id: deltaID("x"))))

        let explanation = try explainer.explain(node: deltaID("x"), in: copy, of: file)
        XCTAssertEqual(explanation.node?.id, deltaID("x"))
        XCTAssertEqual(explanation.query, .node(id: deltaID("x")))
        XCTAssertEqual(explanation.function.id, copy.id)
        XCTAssertNotEqual(explanation.function.id, function.id)
        XCTAssertEqual(try explainer.explain(node: deltaID("x"), in: function, of: file).function.id, function.id)
    }

    func testANodeTheFunctionLacksIsNotFound() throws {
        let report = ExplainFixture.report()
        let file = try XCTUnwrap(report.files.first)
        let function = try XCTUnwrap(file.functionDeltas.first)
        let missing = StableID(rawValue: "missing")
        XCTAssertThrowsError(try FlowExplainer(report: report).explain(node: missing, in: function, of: file)) {
            XCTAssertEqual($0 as? FlowExplainError, .notFound(.node(id: missing)))
        }
    }
}
