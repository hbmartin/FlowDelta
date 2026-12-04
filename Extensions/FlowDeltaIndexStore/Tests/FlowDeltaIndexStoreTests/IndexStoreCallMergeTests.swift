import FlowDeltaCore
@testable import FlowDeltaIndexStore
import XCTest

/// The rules by which the index store's calls confirm, add and drop call-graph edges, without an index.
final class IndexStoreCallMergeTests: XCTestCase {
    private func id(_ value: String) -> StableID {
        StableID(namespace: "test", components: [value])
    }

    private func node(_ name: String, external: Bool = false) -> CallGraphNode {
        CallGraphNode(id: id(name), name: name, state: .modified, external: external)
    }

    func testOnlyEdgesTheTargetKeepsToCalleesTheIndexKnowsGiveWay() {
        let graph = CallGraph(
            nodes: [
                node("caller()"), node("Known.render()"), node("Unknown.render()"), node("Other.render()"),
                node("render", external: true)
            ],
            edges: [
                // The index never located `Unknown.render()`, so it cannot tell whether the call is to it.
                CallGraphEdge(caller: id("caller()"), callee: id("Unknown.render()"), state: .added, resolution: .name),
                // The index reads only the target, so a call that the target removes stays.
                CallGraphEdge(caller: id("caller()"), callee: id("Known.render()"), state: .removed, resolution: .name),
                CallGraphEdge(caller: id("caller()"), callee: id("render"), state: .removed)
            ]
        )
        let calls = [IndexedCall(
            caller: id("caller()"),
            callee: id("Other.render()"),
            resolution: .index,
            calleeName: "render"
        )]

        let merged = IndexStoreCallMerge.merge(
            calls,
            into: graph,
            addedNodes: [],
            locatedNodes: [id("Known.render()"), id("Other.render()")]
        )

        XCTAssertEqual(merged.nodes, graph.nodes)
        XCTAssertEqual(merged.edges, CallGraph(
            nodes: [],
            edges: graph.edges + [CallGraphEdge(
                caller: id("caller()"),
                callee: id("Other.render()"),
                state: .retained,
                resolution: .index
            )]
        ).edges)
    }

    func testAPairIsIndexWhenAnyOfItsCallsIsAndANameMatchConfirmsNothing() {
        let graph = CallGraph(
            nodes: [node("caller()"), node("first()"), node("second()"), node("third()")],
            edges: [CallGraphEdge(caller: id("caller()"), callee: id("third()"), state: .added)]
        )
        let calls = [
            IndexedCall(caller: id("caller()"), callee: id("first()"), resolution: .name, calleeName: "first"),
            IndexedCall(caller: id("caller()"), callee: id("first()"), resolution: .index, calleeName: "first"),
            IndexedCall(caller: id("caller()"), callee: id("first()"), resolution: .name, calleeName: "first"),
            IndexedCall(caller: id("caller()"), callee: id("second()"), resolution: .name, calleeName: "second"),
            IndexedCall(caller: id("caller()"), callee: id("third()"), resolution: .name, calleeName: "third")
        ]

        for order in [calls, calls.reversed()] {
            let merged = IndexStoreCallMerge.merge(order, into: graph, addedNodes: [], locatedNodes: [])

            XCTAssertEqual(merged.edges, CallGraph(nodes: [], edges: [
                CallGraphEdge(caller: id("caller()"), callee: id("first()"), state: .retained, resolution: .index),
                CallGraphEdge(caller: id("caller()"), callee: id("second()"), state: .retained, resolution: .name),
                CallGraphEdge(caller: id("caller()"), callee: id("third()"), state: .added)
            ]).edges)
        }
    }
}
