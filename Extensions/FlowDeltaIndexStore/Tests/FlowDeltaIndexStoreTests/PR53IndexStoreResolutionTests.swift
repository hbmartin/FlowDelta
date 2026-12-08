import FlowDeltaCore
import FlowDeltaIndexStore
import Foundation
import XCTest

final class PR53IndexStoreResolutionTests: XCTestCase {
    func testCallerMatchingWithAnUnlocatedTestNamedCandidate() throws {
        let fixture = try IndexStoreFixture(files: [
            "Sources/App.swift": "func caller() { helper() }\nfunc helper() {}"
        ], checkout: "proj")
        defer { fixture.remove() }
        let path = try XCTUnwrap(fixture.sourceFiles.first)
        let root = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
        let testPath = root.appendingPathComponent("Tests/CallerTests.swift").path
        let caller = CallGraphNode(
            id: StableID(namespace: "probe", components: ["prod"]), name: "caller()", path: path, state: .retained
        )
        let helper = CallGraphNode(
            id: StableID(namespace: "probe", components: ["helper"]), name: "helper()", path: path, state: .retained
        )
        let test = CallGraphNode(
            id: StableID(namespace: "probe", components: ["test"]), name: "caller()", path: testPath, state: .retained
        )
        let graph = CallGraph(nodes: [caller, helper, test], edges: [])
        let enriched = try fixture.enricher.enrich(graph, sourceFiles: [path])
        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
        ])
    }
}
