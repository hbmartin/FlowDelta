import FlowDeltaCore
import FlowDeltaIndexStore
import Foundation
import XCTest

/// How the enricher marks, confirms and corrects the source-derived call graph's edges.
final class IndexStoreCallResolutionTests: XCTestCase {
    private typealias Fixture = IndexStoreFixture

    private func id(_ value: String) -> StableID {
        StableID(namespace: "test", components: [value])
    }

    private func fixture(_ files: [String: String]) throws -> Fixture {
        let fixture = try Fixture(files: files)
        addTeardownBlock { fixture.remove() }
        return fixture
    }

    func testIndexedEdgesAreMarkedIndexAndUpgradeAHeuristicEdgeKeepingItsState() throws {
        let fixture = try fixture(["Lib.swift": """
        func helper(_ value: Int) -> Int { value }
        func other(_ value: Int) -> Int { value }
        func caller() -> Int { helper(other(1)) }
        """])
        let graph = CallGraph(
            nodes: [
                Fixture.node(id("helper"), "helper(_ value: Int)", path: "Lib.swift", lines: 0 ... 0),
                Fixture.node(id("other"), "other(_ value: Int)", path: "Lib.swift", lines: 1 ... 1),
                Fixture.node(id("caller"), "caller()", path: "Lib.swift", lines: 2 ... 2)
            ],
            edges: [CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .name)]
        )

        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .index),
            CallGraphEdge(caller: id("caller"), callee: id("other"), state: .retained, resolution: .index)
        ].sorted { $0.id < $1.id })
        XCTAssertEqual(enriched.nodes, graph.nodes)
        XCTAssertEqual(try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles.reversed()), enriched)
    }

    func testAHeuristicCallToAnExternalNameGivesWayToTheIndexedInternalCallee() throws {
        let fixture = try fixture(["Lib.swift": """
        struct Grid { func groups(of value: Int) -> [Int] { [value] } }
        func caller(_ grid: Grid) -> Int { grid.groups(of: 1).count }
        """])
        let external = CallGraphNode(id: id("external.groups"), name: "groups", state: .retained, external: true)
        let unrelated = CallGraphNode(id: id("external.reduce"), name: "reduce", state: .retained, external: true)
        let graph = CallGraph(
            nodes: [
                Fixture.node(id("groups"), "Grid.groups(of value: Int)", path: "Lib.swift", lines: 0 ... 0),
                Fixture.node(id("caller"), "caller(_ grid: Grid)", path: "Lib.swift", lines: 1 ... 1),
                external,
                unrelated
            ],
            edges: [
                CallGraphEdge(caller: id("caller"), callee: external.id, state: .added),
                CallGraphEdge(caller: id("caller"), callee: unrelated.id, state: .added)
            ]
        )

        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

        // The index also records implicit calls, such as the array literal's initializer and `count`'s getter.
        let sourceNodes = Set(graph.nodes.map(\.id))
        XCTAssertEqual(enriched.edges.filter { sourceNodes.contains($0.callee) }, [
            CallGraphEdge(caller: id("caller"), callee: id("groups"), state: .retained, resolution: .index),
            CallGraphEdge(caller: id("caller"), callee: unrelated.id, state: .added)
        ].sorted { $0.id < $1.id })
        XCTAssertFalse(enriched.nodes.contains(external))
        XCTAssertTrue(enriched.nodes.contains(unrelated))
    }

    func testAUSRContradictsAHeuristicCallMatchedOnlyByName() throws {
        let fixture = try fixture([
            "Grid.swift": """
            struct Grid { func groups(of value: Int) -> [Int] { [value] } }
            """,
            "Rows.swift": """
            struct Rows { func groups(of value: Int) -> [Int] { [] } }
            func guessed(_ rows: Rows) -> Int { rows.groups(of: 1).count }
            func confirmed(_ grid: Grid) -> Int { grid.groups(of: 2).count }
            func legacy(_ rows: Rows) -> Int { rows.groups(of: 3).count }
            """
        ])
        let graph = CallGraph(
            nodes: [
                Fixture.node(id("groups"), "Grid.groups(of value: Int)", path: "Grid.swift", lines: 0 ... 0),
                Fixture.node(id("guessed"), "guessed(_ rows: Rows)", path: "Rows.swift", lines: 1 ... 1),
                Fixture.node(id("confirmed"), "confirmed(_ grid: Grid)", path: "Rows.swift", lines: 2 ... 2),
                Fixture.node(id("legacy"), "legacy(_ rows: Rows)", path: "Rows.swift", lines: 3 ... 3)
            ],
            edges: [
                CallGraphEdge(caller: id("guessed"), callee: id("groups"), state: .added, resolution: .name),
                CallGraphEdge(caller: id("confirmed"), callee: id("groups"), state: .added, resolution: .name),
                CallGraphEdge(caller: id("legacy"), callee: id("groups"), state: .retained)
            ]
        )

        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

        XCTAssertFalse(enriched.edges.contains { $0.caller == id("guessed") && $0.callee == id("groups") })
        let rowsGroups = try XCTUnwrap(enriched.nodes.first { $0.external && $0.name == "groups(of:)" })
        XCTAssertTrue(enriched.edges.contains(
            CallGraphEdge(caller: id("guessed"), callee: rowsGroups.id, state: .retained, resolution: .index)
        ))
        XCTAssertTrue(enriched.edges.contains(
            CallGraphEdge(caller: id("confirmed"), callee: id("groups"), state: .added, resolution: .index)
        ))
        // Only a call that the source graph matched by name alone gives way.
        XCTAssertTrue(enriched.edges.contains(
            CallGraphEdge(caller: id("legacy"), callee: id("groups"), state: .retained)
        ))
    }

    func testANameFallbackFromProductionCodeSkipsTestPathsButATestSeesThem() throws {
        let fixture = try fixture([
            "App.swift": """
            func helper(_ value: Int) -> Int { value }
            func caller() -> Int { helper(1) }
            """,
            "Tests/AppTests/AppTests.swift": """
            func testCaller() -> Int { helper(2) }
            """
        ])
        // The index has no definition at the test helper's place, so only its name can match it.
        let testHelper = Fixture.node(
            id("testHelper"),
            "helper(_ value: Int)",
            path: "Tests/AppTests/HelperTests.swift",
            lines: 0 ... 0
        )
        let graph = CallGraph(
            nodes: [
                testHelper,
                Fixture.node(id("caller"), "caller()", path: "App.swift", lines: 1 ... 1),
                Fixture.node(id("testCaller"), "testCaller()", path: "Tests/AppTests/AppTests.swift", lines: 0 ... 0)
            ],
            edges: []
        )

        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

        XCTAssertFalse(enriched.edges.contains { $0.caller == id("caller") && $0.callee == testHelper.id })
        let helper = try XCTUnwrap(enriched.nodes.first { $0.external && $0.name == "helper(_:)" })
        XCTAssertTrue(enriched.edges.contains(
            CallGraphEdge(caller: id("caller"), callee: helper.id, state: .retained, resolution: .index)
        ))
        XCTAssertTrue(enriched.edges.contains(
            CallGraphEdge(caller: id("testCaller"), callee: testHelper.id, state: .retained, resolution: .name)
        ))
    }
}
