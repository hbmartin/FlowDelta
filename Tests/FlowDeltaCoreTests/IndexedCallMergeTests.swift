import FlowDeltaCore
import XCTest

/// The rules by which an index's calls confirm, add and drop call-graph edges, without an index.
final class IndexedCallMergeTests: XCTestCase {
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

        let merged = IndexedCallMerge.merge(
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

    func testVerifiedTargetRestoresConfirmedRemovedEdgeAndKeepsUncoveredEdges() {
        let caller = id("caller()")
        let removed = CallGraphEdge(caller: caller, callee: id("save()"), state: .removed, resolution: .direct)
        let alias = CallGraphEdge(caller: caller, callee: id("renamed"), state: .added)
        let uncovered = CallGraphEdge(caller: caller, callee: id("sideEffect"), state: .added)
        let graph = CallGraph(
            nodes: [
                node("caller()"),
                node("save()"),
                node("renamed", external: true),
                node("sideEffect", external: true)
            ],
            edges: [removed, alias, uncovered]
        )
        let merged = IndexedCallMerge.mergeVerifiedTarget(
            [.init(caller: caller, callee: id("save()"), resolution: .index, calleeName: "save")],
            into: graph,
            addedNodes: [],
            replacingEdges: [alias.id]
        )
        XCTAssertEqual(Set(merged.edges), [uncovered, .init(
            id: removed.id, caller: caller, callee: id("save()"), state: .retained, resolution: .index
        )])
        XCTAssertFalse(merged.nodes.contains(where: { $0.id == id("renamed") }))
    }

    func testAddedNodesJoinTheGraphAndANameMatchYieldsToTheSourcesExternalCall() {
        let graph = CallGraph(
            nodes: [node("caller()"), node("log", external: true), node("Logger.log()")],
            edges: [CallGraphEdge(caller: id("caller()"), callee: id("log"), state: .added)]
        )
        let calls = [
            // The source already calls an external `log`, so a call matched to an internal `log` only by name adds
            // nothing.
            IndexedCall(caller: id("caller()"), callee: id("Logger.log()"), resolution: .name, calleeName: "log"),
            IndexedCall(caller: id("caller()"), callee: id("print"), resolution: .index, calleeName: "print")
        ]

        // An added node with an ID the graph has leaves the graph's node alone.
        let duplicate = CallGraphNode(id: id("caller()"), name: "other", state: .added)
        let merged = IndexedCallMerge.merge(
            calls,
            into: graph,
            addedNodes: [node("print", external: true), duplicate],
            locatedNodes: []
        )

        XCTAssertEqual(Set(merged.nodes.map(\.name)), ["caller()", "log", "Logger.log()", "print"])
        XCTAssertEqual(Set(merged.edges), [
            CallGraphEdge(caller: id("caller()"), callee: id("log"), state: .added),
            CallGraphEdge(caller: id("caller()"), callee: id("print"), state: .retained, resolution: .index)
        ])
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
            let merged = IndexedCallMerge.merge(order, into: graph, addedNodes: [], locatedNodes: [])

            XCTAssertEqual(merged.edges, CallGraph(nodes: [], edges: [
                CallGraphEdge(caller: id("caller()"), callee: id("first()"), state: .retained, resolution: .index),
                CallGraphEdge(caller: id("caller()"), callee: id("second()"), state: .retained, resolution: .name),
                CallGraphEdge(caller: id("caller()"), callee: id("third()"), state: .added)
            ]).edges)
        }
    }
}
