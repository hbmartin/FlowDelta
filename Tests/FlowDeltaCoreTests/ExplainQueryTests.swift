import FlowDeltaCore
import XCTest

/// A query names one node, function or line, and resolves to exactly one function delta and at most one node, or
/// fails with the candidates it could not choose between.
final class ExplainQueryTests: XCTestCase {
    private typealias Node = ExplainFixture.Node

    private let explainer = FlowExplainer(report: ExplainFixture.report())

    private func deltaID(_ name: String) -> StableID {
        ExplainFixture.deltaID(name)
    }

    func testNodeQueryTakesTheDeltaIDOrEitherSideID() throws {
        let ids = [deltaID("x"), ExplainFixture.graphID("old", "x"), ExplainFixture.graphID("new", "x")]
        for id in ids {
            let explanation = try explainer.explain(.node(id: id))
            XCTAssertEqual(explanation.node?.id, deltaID("x"), "\(id)")
            XCTAssertEqual(explanation.function.id, StableID(rawValue: "shippingTotal.function"))
            XCTAssertEqual(explanation.query, .node(id: id))
        }
        let removed = try explainer.explain(.node(id: ExplainFixture.graphID("old", "p")))
        XCTAssertEqual(removed.node?.id, deltaID("p"))
        XCTAssertNil(removed.node?.newNodeID)
    }

    func testFunctionQueryTakesQualifiedThenShorterNames() throws {
        for name in ["Cart.shippingTotal(items:)", "Cart.shippingTotal", "shippingTotal(items:)", "shippingTotal"] {
            let explanation = try explainer.explain(.function(name: name))
            XCTAssertEqual(explanation.function.name, "Cart.shippingTotal(items:)", name)
            XCTAssertNil(explanation.node, name)
        }
        let removed = try explainer.explain(.function(name: "legacyDiscount"))
        XCTAssertEqual(removed.function.name, "Cart.legacyDiscount(_:)")
        XCTAssertEqual(removed.function.path, ExplainFixture.path)
    }

    func testAmbiguousFunctionListsEveryCandidate() throws {
        let nodes = [Node(name: "a", state: .added, lines: 2 ... 2)]
        let first = ExplainFixture.function(
            "first",
            qualifiedName: "Tax.total()",
            path: "Sources/Tax.swift",
            nodes: nodes
        )
        let second = ExplainFixture.function(
            "second",
            qualifiedName: "Fee.total()",
            path: "Sources/Fee.swift",
            nodes: nodes
        )
        let explainer = FlowExplainer(report: ExplainFixture.report([first, second]))

        XCTAssertThrowsError(try explainer.explain(.function(name: "total"))) { error in
            guard case let FlowExplainError.ambiguous(query, candidates) = error else {
                return XCTFail("Expected an ambiguous query, got \(error)")
            }
            XCTAssertEqual(query, .function(name: "total"))
            XCTAssertEqual(candidates.map(\.functionName), ["Fee.total()", "Tax.total()"])
            XCTAssertEqual(candidates.map(\.path), ["Sources/Fee.swift", "Sources/Tax.swift"])
            XCTAssertEqual(candidates.map(\.line), [0, 0])
            XCTAssertEqual(
                (error as? FlowExplainError)?.description,
                "`total` matches 2 functions: Fee.total() in Sources/Fee.swift:1, Tax.total() in Sources/Tax.swift:1."
            )
        }
        XCTAssertEqual(try explainer.explain(.function(name: "Tax.total()")).function.path, "Sources/Tax.swift")
    }

    func testAmbiguousNodeIDListsEveryNode() throws {
        let function = ExplainFixture.shippingTotal
        let copy = FunctionFlowDelta(
            id: function.id,
            entityChange: function.entityChange,
            editScript: nil,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph,
            nodes: function.nodes,
            edges: function.edges
        )
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            files: [
                FileFlowDelta(
                    comparison: FileComparison(old: nil, new: SourceSnapshot(
                        path: ExplainFixture.path, revision: RevisionIdentity("head"), language: .swift, text: ""
                    )),
                    entityChanges: [function.entityChange],
                    functionDeltas: [function, copy]
                )
            ]
        )

        XCTAssertThrowsError(try FlowExplainer(report: report).explain(.node(id: deltaID("x")))) { error in
            guard case let FlowExplainError.ambiguous(_, candidates) = error else {
                return XCTFail("Expected an ambiguous query, got \(error)")
            }
            XCTAssertEqual(candidates.count, 2)
            XCTAssertEqual(candidates.map(\.nodeID), [deltaID("x"), deltaID("x")])
            XCTAssertEqual(candidates.map(\.label), ["total += item.tax", "total += item.tax"])
            XCTAssertEqual(candidates.map(\.line), [5, 5])
        }
    }

    func testLocationResolvesToTheInnermostNodeOnTheLine() throws {
        let expected = [2: "r0", 3: "t", 4: "f", 5: "i", 6: "x", 7: "i", 8: "f", 9: "fee", 10: "ret"]
        for (line, name) in expected.sorted(by: { $0.key < $1.key }) {
            let explanation = try explainer.explain(.location(path: ExplainFixture.path, line: line))
            XCTAssertEqual(explanation.node?.id, deltaID(name), "line \(line)")
        }
        let dotted = try explainer.explain(.location(path: "./Sources/Cart.swift", line: 6))
        XCTAssertEqual(dotted.node?.id, deltaID("x"))
    }

    func testLocationWithoutANodeExplainsItsFunction() throws {
        for line in [1, 11] {
            let explanation = try explainer.explain(.location(path: ExplainFixture.path, line: line))
            XCTAssertNil(explanation.node, "line \(line)")
            XCTAssertEqual(explanation.function.name, "Cart.shippingTotal(items:)")
        }
    }

    func testLocationUsesTheBaseOnlyWhereTheTargetHasNoDeclaration() throws {
        let removed = try explainer.explain(.location(path: ExplainFixture.path, line: 14))
        XCTAssertEqual(removed.node?.id, ExplainFixture.deltaID("d", in: "legacyDiscount"))
        XCTAssertEqual(removed.function.name, "Cart.legacyDiscount(_:)")

        let declaration = try explainer.explain(.location(path: ExplainFixture.path, line: 13))
        XCTAssertNil(declaration.node)
        XCTAssertEqual(declaration.function.name, "Cart.legacyDiscount(_:)")

        // Old line 9 held the removed `print(fee)`, but new line 9 is `let fee`, and the target wins.
        let target = try explainer.explain(.location(path: ExplainFixture.path, line: 9))
        XCTAssertEqual(target.node?.id, deltaID("fee"))
    }

    func testUnknownQueriesAreNotFound() {
        let queries: [FlowExplainQuery] = [
            .node(id: StableID(rawValue: "missing")),
            .function(name: "missing"),
            .function(name: ""),
            .location(path: ExplainFixture.path, line: 12),
            .location(path: ExplainFixture.path, line: 0),
            .location(path: "Sources/Other.swift", line: 2)
        ]
        for query in queries {
            XCTAssertThrowsError(try explainer.explain(query), "\(query)") { error in
                XCTAssertEqual(error as? FlowExplainError, .notFound(query))
            }
        }
    }

    func testQueriesAndErrorsDescribeThemselves() {
        XCTAssertEqual(FlowExplainQuery.node(id: StableID(rawValue: "n:1")).description, "node n:1")
        XCTAssertEqual(FlowExplainQuery.function(name: "Cart.total()").description, "`Cart.total()`")
        XCTAssertEqual(FlowExplainQuery.location(path: "a.swift", line: 3).description, "a.swift:3")
        XCTAssertEqual(
            FlowExplainError.notFound(.location(path: "a.swift", line: 3)).description,
            "Nothing in the delta matches a.swift:3."
        )
    }

    func testQueriesRoundTripThroughJSONWithLabelledValues() throws {
        let queries: [FlowExplainQuery] = [
            .node(id: StableID(rawValue: "n")), .function(name: "f"), .location(path: "a.swift", line: 3)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(queries)

        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            #"[{"node":{"id":"n"}},{"function":{"name":"f"}},{"location":{"line":3,"path":"a.swift"}}]"#
        )
        XCTAssertEqual(try JSONDecoder().decode([FlowExplainQuery].self, from: data), queries)
    }
}
