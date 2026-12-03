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
        let names = [
            "Cart.shippingTotal(items: [Item])", "Cart.shippingTotal", "shippingTotal(items: [Item])", "shippingTotal"
        ]
        for name in names {
            let explanation = try explainer.explain(.function(name: name))
            XCTAssertEqual(explanation.function.name, "Cart.shippingTotal(items: [Item])", name)
            XCTAssertNil(explanation.node, name)
            XCTAssertNil(explanation.side, "Only a location is read on one side")
        }
        let removed = try explainer.explain(.function(name: "legacyDiscount"))
        XCTAssertEqual(removed.function.name, "Cart.legacyDiscount(_ total: Int)")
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

    func testFunctionCandidatesReadPathAndLineFromOneSide() throws {
        // `Fee.total()` was removed; `Tax.total()` moved from OldTax.swift lines 7–9 to Tax.swift lines 2–4.
        let removed = ExplainFixture.function(
            "removed",
            qualifiedName: "Fee.total()",
            path: "Sources/Fee.swift",
            lines: nil,
            oldLines: 13 ... 15,
            nodes: [Node(name: "a", state: .removed, oldLines: 14 ... 14)]
        )
        let moved = ExplainFixture.function(
            "moved",
            qualifiedName: "Tax.total()",
            path: "Sources/Tax.swift",
            oldPath: "Sources/OldTax.swift",
            lines: 2 ... 4,
            oldLines: 7 ... 9,
            nodes: [Node(name: "a", state: .modified, lines: 3 ... 3, oldLines: 8 ... 8)],
            kind: .moved
        )
        let explainer = FlowExplainer(report: ExplainFixture.report([removed, moved]))

        XCTAssertThrowsError(try explainer.explain(.function(name: "total"))) { error in
            guard case let FlowExplainError.ambiguous(_, candidates) = error else {
                return XCTFail("Expected an ambiguous query, got \(error)")
            }
            XCTAssertEqual(candidates.map(\.side), [.base, .target])
            XCTAssertEqual(
                (error as? FlowExplainError)?.description,
                "`total` matches 2 functions: Fee.total() in Sources/Fee.swift:13 (base), "
                    + "Tax.total() in Sources/Tax.swift:2."
            )
        }
    }

    /// A report holding `function` twice, so every node ID in it is ambiguous.
    private func duplicating(_ function: FunctionFlowDelta) -> RevisionFlowDeltaReport {
        let copy = FunctionFlowDelta(
            id: function.id,
            entityChange: function.entityChange,
            editScript: nil,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph,
            nodes: function.nodes,
            edges: function.edges
        )
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            files: [
                FileFlowDelta(
                    comparison: FileComparison(old: nil, new: SourceSnapshot(
                        path: function.path, revision: RevisionIdentity("head"), language: .swift, text: ""
                    )),
                    entityChanges: [function.entityChange],
                    functionDeltas: [function, copy]
                )
            ]
        )
    }

    func testAmbiguousNodeIDListsEveryNode() throws {
        let report = duplicating(ExplainFixture.shippingTotal)

        XCTAssertThrowsError(try FlowExplainer(report: report).explain(.node(id: deltaID("x")))) { error in
            guard case let FlowExplainError.ambiguous(_, candidates) = error else {
                return XCTFail("Expected an ambiguous query, got \(error)")
            }
            XCTAssertEqual(candidates.count, 2)
            XCTAssertEqual(candidates.map(\.nodeID), [deltaID("x"), deltaID("x")])
            XCTAssertEqual(candidates.map(\.label), ["total += item.tax", "total += item.tax"])
            XCTAssertEqual(candidates.map(\.line), [5, 5])
            XCTAssertEqual(candidates.map(\.side), [.target, .target])
        }
    }

    func testARemovedNodeCandidateNamesItsBaseFileAndLine() throws {
        // `price` moved from Old.swift to Pricing.swift and lost `print(value)` on base line 5.
        let price = ExplainFixture.function(
            "price",
            qualifiedName: "price(_ value: Int)",
            name: "price",
            path: "Sources/Pricing.swift",
            oldPath: "Sources/Old.swift",
            lines: 6 ... 9,
            oldLines: 3 ... 7,
            nodes: [Node(name: "log", state: .removed, label: "print(value)", oldLines: 5 ... 5)],
            kind: .moved
        )
        let report = duplicating(price)
        let query = FlowExplainQuery.node(id: ExplainFixture.deltaID("log", in: "price"))

        XCTAssertThrowsError(try FlowExplainer(report: report).explain(query)) { error in
            guard case let FlowExplainError.ambiguous(_, candidates) = error else {
                return XCTFail("Expected an ambiguous query, got \(error)")
            }
            XCTAssertEqual(candidates.map(\.path), ["Sources/Old.swift", "Sources/Old.swift"])
            XCTAssertEqual(candidates.map(\.line), [4, 4])
            XCTAssertEqual(candidates.map(\.side), [.base, .base])
            XCTAssertEqual(
                candidates.first?.description,
                "`print(value)` in price(_ value: Int) at Sources/Old.swift:5 (base)"
            )
        }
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
            FlowExplainQuery.location(path: "a.swift", line: 3, side: .base).description,
            "a.swift:3 in the base"
        )
        XCTAssertEqual(
            FlowExplainQuery.location(path: "a.swift", line: 3, side: .target).description,
            "a.swift:3 in the target"
        )
        XCTAssertEqual(
            FlowExplainError.notFound(.location(path: "a.swift", line: 3)).description,
            "Nothing in the delta matches a.swift:3."
        )
    }

    func testQueriesRoundTripThroughJSONWithLabelledValues() throws {
        let queries: [FlowExplainQuery] = [
            .node(id: StableID(rawValue: "n")),
            .function(name: "f"),
            .location(path: "a.swift", line: 3),
            .location(path: "a.swift", line: 3, side: .base)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(queries)

        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            #"[{"node":{"id":"n"}},{"function":{"name":"f"}},{"location":{"line":3,"path":"a.swift"}},"#
                + #"{"location":{"line":3,"path":"a.swift","side":"base"}}]"#
        )
        XCTAssertEqual(try JSONDecoder().decode([FlowExplainQuery].self, from: data), queries)
    }
}
