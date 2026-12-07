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

    func testADefinitionOutsideTheGraphRemainsExternalForProductionAndTestCallers() throws {
        // A checkout below a directory named like a test directory is still production code inside the repository.
        for checkout in ["", "test/specs"] {
            let fixture = try Fixture(
                files: [
                    "App.swift": """
                    func helper(_ value: Int) -> Int { value }
                    func caller() -> Int { helper(1) }
                    func unlisted() -> Int { helper(3) }
                    """,
                    "Tests/AppTests/AppTests.swift": """
                    func testCaller() -> Int { helper(2) }
                    """
                ],
                checkout: checkout
            )
            addTeardownBlock { fixture.remove() }
            // This node shares a name with the indexed helper but has a different declaration.
            let testHelper = Fixture.node(
                id("testHelper"),
                "helper(_ value: Int)",
                path: "Tests/AppTests/HelperTests.swift",
                lines: 0 ... 0
            )
            // `unlisted()` is no node, so its calls are read from its file's path rather than from a node's.
            let graph = CallGraph(
                nodes: [
                    testHelper,
                    Fixture.node(id("caller"), "caller()", path: "App.swift", lines: 1 ... 1),
                    Fixture.node(
                        id("testCaller"),
                        "testCaller()",
                        path: "Tests/AppTests/AppTests.swift",
                        lines: 0 ... 0
                    )
                ],
                edges: []
            )

            let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

            XCTAssertFalse(enriched.edges.contains { $0.callee == testHelper.id }, checkout)
            let helper = try XCTUnwrap(enriched.nodes.first { $0.external && $0.name == "helper(_:)" }, checkout)
            XCTAssertTrue(enriched.edges.contains(
                CallGraphEdge(caller: id("caller"), callee: helper.id, state: .retained, resolution: .index)
            ), checkout)
            XCTAssertTrue(enriched.edges.contains(
                CallGraphEdge(caller: id("testCaller"), callee: helper.id, state: .retained, resolution: .index)
            ), checkout)
        }
    }

    func testAnImplicitDefinitionLocatesNoNode() throws {
        // The struct's implicit `init()` is defined where its name is, on the same line as `groups()`.
        let fixture = try fixture([
            "Grid.swift": """
            struct Grid { func groups() -> [Int] { [] } }
            """,
            "Build.swift": """
            func build() -> Grid { Grid() }
            """
        ])
        // A range over the whole line, as coarse as a line, holds the implicit definition too.
        let graph = CallGraph(
            nodes: [
                Fixture.node(id("groups"), "Grid.groups()", path: "Grid.swift", lines: 0 ... 0),
                Fixture.node(id("build"), "build()", path: "Build.swift", lines: 0 ... 0)
            ],
            edges: []
        )
        let build = fixture.sourceFiles.filter { $0.hasSuffix("/Build.swift") }

        // With Grid.swift among the source files, its definitions are read up front; without it, from the index.
        for sourceFiles in [fixture.sourceFiles, build] {
            let enriched = try fixture.enricher.enrich(graph, sourceFiles: sourceFiles)

            XCTAssertFalse(enriched.edges.contains { $0.callee == id("groups") }, "\(enriched.edges)")
            let initializer = try XCTUnwrap(enriched.nodes.first { $0.external && $0.name == "init()" })
            XCTAssertTrue(enriched.edges.contains(
                CallGraphEdge(caller: id("build"), callee: initializer.id, state: .retained, resolution: .index)
            ))
        }
    }

    func testDefinitionsOnOneLineLocateTheNodesWhoseColumnsHoldThem() throws {
        let fixture = try fixture(["Lib.swift": """
        func first() -> Int { 1 }; func second() -> Int { first() }
        """])
        let graph = CallGraph(
            nodes: [
                Fixture.node(id("first"), "first()", path: "Lib.swift", lines: 0 ... 0, columns: 0 ..< 25),
                Fixture.node(id("second"), "second()", path: "Lib.swift", lines: 0 ... 0, columns: 27 ..< 59)
            ],
            edges: []
        )

        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: id("second"), callee: id("first"), state: .retained, resolution: .index)
        ])
    }

    func testNonASCIITextBeforeDefinitionsOnOneLineKeepsBothLocations() throws {
        let prefix = "/* " + String(repeating: "🧪", count: 14) + " */ "
        let first = "func first() -> Int { 1 }"
        let second = "func second() -> Int { first() }"
        let source = prefix + first + "; " + second
        let columns = { (text: String) -> Range<Int> in
            let range = (source as NSString).range(of: text)
            return range.location ..< range.location + range.length
        }
        let fixture = try fixture(["Lib.swift": source])
        let graph = CallGraph(
            nodes: [
                Fixture.node(id("first"), "first()", path: "Lib.swift", lines: 0 ... 0, columns: columns(first)),
                Fixture.node(id("second"), "second()", path: "Lib.swift", lines: 0 ... 0, columns: columns(second))
            ],
            edges: []
        )

        XCTAssertEqual(try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles).edges, [
            CallGraphEdge(caller: id("second"), callee: id("first"), state: .retained, resolution: .index)
        ])
    }

    func testNestedIndexedDefinitionsUseTheInnermostMatchingRange() throws {
        let fixture = try Fixture(files: ["Nested.swift": """
        func helper() -> Int { 1 }
        func outer() -> Int {
            func inner() -> Int { helper() }
            return inner()
        }
        """], includeLocalSymbols: true)
        addTeardownBlock { fixture.remove() }
        let graph = CallGraph(nodes: [
            Fixture.node(id("helper"), "helper()", path: "Nested.swift", lines: 0 ... 0),
            Fixture.node(id("outer"), "outer()", path: "Nested.swift", lines: 1 ... 4),
            Fixture.node(id("inner"), "inner()", path: "Nested.swift", lines: 2 ... 2, columns: 4 ..< 36)
        ], edges: [])

        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)

        XCTAssertEqual(enriched.nodes, graph.nodes)
        XCTAssertEqual(Set(enriched.edges), [
            CallGraphEdge(caller: id("outer"), callee: id("inner"), state: .retained, resolution: .index),
            CallGraphEdge(caller: id("inner"), callee: id("helper"), state: .retained, resolution: .index)
        ])
    }

    func testRelocatedSourcesCanEnrichTheGraphAndUnreadableSourcesPreserveIt() throws {
        let caller = "/* 🧪🧪 */ func caller() -> Int { helper() }"
        let helper = "/* 🧪🧪 */ func helper() -> Int { 1 }"
        let fixture = try Fixture(files: ["Caller.swift": caller, "Helper.swift": helper], checkout: "original")
        addTeardownBlock { fixture.remove() }
        let oldRoot = fixture.root.appendingPathComponent("original", isDirectory: true)
        let newRoot = fixture.root.appendingPathComponent("local", isDirectory: true)
        let localCaller = newRoot.appendingPathComponent("Caller.swift").path
        let localHelper = newRoot.appendingPathComponent("Helper.swift").path
        let callerColumn = (caller as NSString).range(of: "func caller").location
        let helperColumn = (helper as NSString).range(of: "func helper").location
        let graph = CallGraph(nodes: [
            Fixture.node(id("helper"), "helper()", path: "Helper.swift", lines: 0 ... 0, columns: helperColumn ..< 100),
            Fixture.node(id("caller"), "caller()", path: "Caller.swift", lines: 0 ... 0, columns: callerColumn ..< 100)
        ], edges: [CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .direct)])
        try FileManager.default.moveItem(at: oldRoot, to: newRoot)

        XCTAssertEqual(try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles), graph)
        let mapping = try XCTUnwrap(IndexStoreSourcePathMapping(indexedRoot: oldRoot.path, localRoot: newRoot.path))
        let enricher = try IndexStoreCallGraphEnricher(configuration: IndexStoreConfiguration(
            storePath: fixture.configuration.storePath,
            databasePath: fixture.root.appendingPathComponent("mapped-database").path,
            libraryPath: fixture.configuration.libraryPath,
            sourcePathMapping: mapping
        ))
        let enriched = try enricher.enrich(graph, sourceFiles: [localCaller, localHelper])

        XCTAssertEqual(enriched.nodes, graph.nodes)
        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .index)
        ])
        try FileManager.default.removeItem(atPath: localHelper)
        XCTAssertEqual(try enricher.enrich(graph, sourceFiles: [localCaller, localHelper]), graph)
        try FileManager.default.removeItem(atPath: localCaller)
        XCTAssertEqual(try enricher.enrich(graph, sourceFiles: [localCaller, localHelper]), graph)
    }

    func testSubdirectoryRootsMatchRepositoryRelativePathsAndPreserveAmbiguousEdges() throws {
        let source = "/* 🧪 */ func helper() {}\nfunc caller() { helper() }"
        let fixture = try Fixture(files: ["ios/Lib.swift": source], checkout: "indexed")
        addTeardownBlock { fixture.remove() }
        let indexed = fixture.root.appendingPathComponent("indexed")
        let local = fixture.root.appendingPathComponent("local")
        try FileManager.default.moveItem(at: indexed, to: local)
        let mapping = try XCTUnwrap(IndexStoreSourcePathMapping(
            indexedRoot: indexed.appendingPathComponent("ios").path,
            localRoot: local.appendingPathComponent("ios").path
        ))
        let enricher = try IndexStoreCallGraphEnricher(configuration: IndexStoreConfiguration(
            storePath: fixture.configuration.storePath,
            databasePath: fixture.root.appendingPathComponent("subdirectory-database").path,
            libraryPath: fixture.configuration.libraryPath,
            sourcePathMapping: mapping
        ))
        let nodes = [
            Fixture.node(id("helper"), "helper()", path: "ios/Lib.swift", lines: 0 ... 0),
            Fixture.node(id("caller"), "caller()", path: "ios/Lib.swift", lines: 1 ... 1)
        ]
        let direct = CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .direct)
        let indexedEdge = CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .index)
        let sourceFiles = [local.appendingPathComponent("ios/Lib.swift").path]
        let graph = CallGraph(nodes: nodes, edges: [direct])
        XCTAssertEqual(try enricher.enrich(graph, sourceFiles: sourceFiles).edges, [indexedEdge])

        let competing = CallGraph(
            nodes: nodes + [Fixture.node(id("decoy"), "helper()", path: "Lib.swift", lines: 0 ... 0)],
            edges: [direct]
        )
        XCTAssertEqual(try enricher.enrich(competing, sourceFiles: sourceFiles), competing)
    }

    func testUnanchoredCompetingSuffixesKeepTheInternalGraph() throws {
        let fixture = try fixture(["Sources/Lib.swift": "func helper() {}\nfunc caller() { helper() }"])
        let path = "Sources/Lib.swift"
        let caller = Fixture.node(id("caller"), "caller()", path: path, lines: 1 ... 1)
        let helper = Fixture.node(id("helper"), "helper()", path: path, lines: 0 ... 0)
        let decoy = Fixture.node(id("decoy"), "helper()", path: "Lib.swift", lines: 0 ... 0)
        let edge = CallGraphEdge(caller: caller.id, callee: helper.id, state: .added, resolution: .direct)
        let competing = CallGraph(nodes: [caller, helper, decoy], edges: [edge])
        XCTAssertEqual(try fixture.enricher.enrich(competing, sourceFiles: fixture.sourceFiles), competing)

        let unique = CallGraph(nodes: [caller, helper], edges: [edge])
        let expected = CallGraphEdge(caller: caller.id, callee: helper.id, state: .added, resolution: .index)
        XCTAssertEqual(try fixture.enricher.enrich(unique, sourceFiles: fixture.sourceFiles).edges, [expected])
    }

    func testMappedIndexRejectsALoneShorterGraphPath() throws {
        let fixture = try Fixture(files: [
            "Feature/Caller.swift": "func caller() { helper() }",
            "Feature/Lib.swift": "func helper() {}"
        ], checkout: "indexed")
        addTeardownBlock { fixture.remove() }
        let indexed = fixture.root.appendingPathComponent("indexed")
        let local = fixture.root.appendingPathComponent("local")
        try FileManager.default.moveItem(at: indexed, to: local)
        let feature = local.appendingPathComponent("Feature")
        let sources = ["Caller.swift", "Lib.swift"].map { feature.appendingPathComponent($0).path }
        let caller = Fixture.node(id("caller"), "caller()", path: "Feature/Caller.swift", lines: 0 ... 0)
        let decoy = Fixture.node(id("decoy"), "helper()", path: "Lib.swift", lines: 0 ... 0)
        let nested = Fixture.node(id("nested"), "helper()", path: "Feature/Lib.swift", lines: 0 ... 0)
        let fallback = CallGraph(nodes: [caller, decoy], edges: [])
        let expected = CallGraphEdge(caller: caller.id, callee: nested.id, state: .retained, resolution: .index)
        let cases = [("root", indexed, local), ("subdirectory", indexed.appendingPathComponent("Feature"), feature)]
        for (label, original, replacement) in cases {
            if label == "subdirectory" {
                try Data("gitdir: /tmp/index-fixture".utf8).write(to: local.appendingPathComponent(".git"))
            }
            let mapping = try XCTUnwrap(IndexStoreSourcePathMapping(
                indexedRoot: original.path,
                localRoot: replacement.path
            ))
            let enricher = try IndexStoreCallGraphEnricher(configuration: IndexStoreConfiguration(
                storePath: fixture.configuration.storePath,
                databasePath: fixture.root.appendingPathComponent(label).path,
                libraryPath: fixture.configuration.libraryPath,
                sourcePathMapping: mapping
            ))
            let outside = try enricher.enrich(fallback, sourceFiles: sources)
            let external = try XCTUnwrap(outside.nodes.first { $0.external && $0.name == "helper()" }, label)
            let externalCall = CallGraphEdge(
                caller: caller.id,
                callee: external.id,
                state: .retained,
                resolution: .index
            )
            XCTAssertEqual(outside.edges, [externalCall], label)
            let exact = CallGraph(nodes: [caller, nested], edges: [])
            XCTAssertEqual(try enricher.enrich(exact, sourceFiles: sources).edges, [expected], label)
        }
    }

    func testIndexedPathsAlreadyUnderTheNestedLocalRootAreReadAsIs() throws {
        let source = "/* 🧪 */ func helper() {}\nfunc caller() { helper() }"
        let fixture = try Fixture(files: ["Lib.swift": source], checkout: "indexed")
        addTeardownBlock { fixture.remove() }
        let indexed = fixture.root.appendingPathComponent("indexed")
        let local = indexed.appendingPathComponent("review")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let file = local.appendingPathComponent("Lib.swift")
        try FileManager.default.moveItem(at: indexed.appendingPathComponent("Lib.swift"), to: file)
        let mapping = try XCTUnwrap(IndexStoreSourcePathMapping(indexedRoot: indexed.path, localRoot: local.path))
        let enricher = try IndexStoreCallGraphEnricher(configuration: IndexStoreConfiguration(
            storePath: fixture.configuration.storePath,
            databasePath: fixture.root.appendingPathComponent("mapped-database").path,
            libraryPath: fixture.configuration.libraryPath,
            sourcePathMapping: mapping
        ))
        let edge = CallGraphEdge(caller: id("caller"), callee: id("helper"), state: .added, resolution: .index)
        let graph = CallGraph(nodes: [
            Fixture.node(id("helper"), "helper()", path: "Lib.swift", lines: 0 ... 0),
            Fixture.node(id("caller"), "caller()", path: "Lib.swift", lines: 1 ... 1)
        ], edges: [CallGraphEdge(caller: edge.caller, callee: edge.callee, state: .added, resolution: .direct)])

        XCTAssertEqual(try enricher.enrich(graph, sourceFiles: [file.path]).edges, [edge])
    }

    func testAbsoluteTestPathsAllowFallbackWithoutClassifyingCheckoutAncestors() throws {
        let fixture = try Fixture(
            files: ["Tests/Caller.swift": "func caller() { helper() }\nfunc helper() {}"],
            checkout: "repo"
        )
        defer { fixture.remove() }
        try Fixture.run(
            "/usr/bin/git",
            arguments: ["init", "--quiet", fixture.root.appendingPathComponent("repo").path]
        )
        let path = try XCTUnwrap(fixture.sourceFiles.first)
        let caller = CallGraphNode(id: id("caller"), name: "caller()", path: path, state: .retained)
        let helper = CallGraphNode(id: id("helper"), name: "helper()", path: path, state: .retained)
        let original = CallGraph(nodes: [caller, helper], edges: [])
        let enriched = try fixture.enricher.enrich(original, sourceFiles: fixture.sourceFiles)
        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
        ])
    }

    func testAnAnalyzedSubdirectoryFileCannotClaimAShorterGraphPath() throws {
        let fixture = try Fixture(files: [
            "pkg/Anchor.swift": "func anchor() {}",
            "pkg/Sources/App/Utils.swift": "func actualHelper() {}\nfunc actualCaller() { actualHelper() }"
        ], checkout: "mono")
        defer { fixture.remove() }
        try Fixture.run(
            "/usr/bin/git",
            arguments: ["init", "--quiet", fixture.root.appendingPathComponent("mono").path]
        )
        let graph = CallGraph(nodes: [
            Fixture.node(id("anchor"), "anchor()", path: "Anchor.swift", lines: 0 ... 0),
            Fixture.node(id("decoyHelper"), "decoyHelper()", path: "Utils.swift", lines: 0 ... 0),
            Fixture.node(id("decoyCaller"), "decoyCaller()", path: "Utils.swift", lines: 1 ... 1)
        ], edges: [])
        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)
        XCTAssertFalse(enriched.edges.contains { $0.caller == id("decoyCaller") || $0.callee == id("decoyHelper") })
    }

    func testForeignCheckoutCannotClaimAnAppGraphPath() throws {
        let fixture = try fixture([
            "app/App.swift": "func caller() { helper(); own() }",
            "app/Own.swift": "func own() {}",
            "dependency/Sources/Lib.swift": "func helper() {}"
        ])
        for directory in ["app", "dependency"] {
            try Fixture.run(
                "/usr/bin/git",
                arguments: ["init", "--quiet", fixture.root.appendingPathComponent(directory).path]
            )
        }
        let caller = Fixture.node(id("caller"), "caller()", path: "App.swift", lines: 0 ... 0)
        let own = Fixture.node(id("own"), "own()", path: "Own.swift", lines: 0 ... 0)
        let decoys = ["Sources/Lib.swift", "Lib.swift"].map { path in
            Fixture.node(id(path), "helper()", path: path, lines: 0 ... 0)
        }
        let graph = CallGraph(nodes: [caller, own] + decoys, edges: [])
        let sources = fixture.sourceFiles.filter { $0.contains("/app/") }
        let result = try fixture.enricher.enrich(graph, sourceFiles: sources)
        let external = try XCTUnwrap(result.nodes.first { $0.external && $0.name == "helper()" })
        XCTAssertEqual(Set(result.edges), [
            CallGraphEdge(caller: caller.id, callee: own.id, state: .retained, resolution: .index),
            CallGraphEdge(caller: caller.id, callee: external.id, state: .retained, resolution: .index)
        ])
        XCTAssertEqual(try fixture.enricher.enrich(graph, sourceFiles: sources.reversed()), result)
    }

    func testExplicitMappingSurvivesAnUnrelatedAncestorCheckout() throws {
        let fixture = try Fixture(
            files: ["Lib.swift": "func helper() {}\nfunc caller() { helper() }"],
            checkout: "indexed"
        )
        addTeardownBlock { fixture.remove() }
        let indexed = fixture.root.appendingPathComponent("indexed")
        let ancestor = fixture.root.appendingPathComponent("unrelated")
        let local = ancestor.appendingPathComponent("review")
        try Fixture.run("/usr/bin/git", arguments: ["init", "--quiet", ancestor.path])
        try FileManager.default.moveItem(at: indexed, to: local)
        let mapping = try XCTUnwrap(IndexStoreSourcePathMapping(indexedRoot: indexed.path, localRoot: local.path))
        let enricher = try IndexStoreCallGraphEnricher(configuration: IndexStoreConfiguration(
            storePath: fixture.configuration.storePath,
            databasePath: fixture.root.appendingPathComponent("mapped-database").path,
            libraryPath: fixture.configuration.libraryPath,
            sourcePathMapping: mapping
        ))
        let caller = Fixture.node(id("caller"), "caller()", path: "Lib.swift", lines: 1 ... 1)
        let helper = Fixture.node(id("helper"), "helper()", path: "Lib.swift", lines: 0 ... 0)
        let graph = CallGraph(nodes: [caller, helper], edges: [
            CallGraphEdge(caller: caller.id, callee: helper.id, state: .added, resolution: .direct)
        ])
        let sources = [local.appendingPathComponent("Lib.swift").path]
        XCTAssertEqual(try enricher.enrich(graph, sourceFiles: sources).edges, [
            CallGraphEdge(caller: caller.id, callee: helper.id, state: .added, resolution: .index)
        ])
    }

    func testUnreadableSameNameCalleeKeepsOnlyItsCallersFallback() throws {
        let fixture = try fixture([
            "A.swift": "enum A { static func helper() {} }",
            "B.swift": "enum B { static func helper() {} }",
            "Run.swift": "func caller() { A.helper(); B.helper() }\nfunc other() { B.helper() }"
        ])
        let fallback = CallGraphNode(id: id("external"), name: "helper", state: .added, external: true)
        let callerFallback = CallGraphEdge(caller: id("caller"), callee: fallback.id, state: .added)
        let otherFallback = CallGraphEdge(caller: id("other"), callee: fallback.id, state: .added)
        let graph = CallGraph(nodes: [
            Fixture.node(id("a"), "A.helper()", path: "A.swift", lines: 0 ... 0),
            Fixture.node(id("b"), "B.helper()", path: "B.swift", lines: 0 ... 0),
            Fixture.node(id("caller"), "caller()", path: "Run.swift", lines: 0 ... 0),
            Fixture.node(id("other"), "other()", path: "Run.swift", lines: 1 ... 1),
            fallback
        ], edges: [callerFallback, otherFallback])
        let sources = fixture.sourceFiles.filter { $0.hasSuffix("/Run.swift") }
        let confirmed = Set([id("caller"), id("other")].map {
            CallGraphEdge(caller: $0, callee: id("b"), state: .retained, resolution: .index)
        })

        XCTAssertEqual(try Set(fixture.enricher.enrich(graph, sourceFiles: sources).edges), confirmed.union([
            CallGraphEdge(caller: id("caller"), callee: id("a"), state: .retained, resolution: .index)
        ]))
        let missing = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/A.swift") })
        try FileManager.default.removeItem(atPath: missing)
        XCTAssertEqual(try Set(fixture.enricher.enrich(graph, sourceFiles: sources).edges), confirmed.union([
            callerFallback
        ]))
    }
}

extension IndexStoreCallResolutionTests {
    func testAbsoluteCandidatesUseTheirCheckoutRelativeTestRole() throws {
        let checkout = "test/specs/repo"
        let fixture = try Fixture(files: [
            "Caller.swift": "func caller() { helper() }\nfunc helper() {}",
            "Tests/Other.swift": "func testAnchor() {}"
        ], checkout: checkout)
        defer { fixture.remove() }
        try Fixture.run(
            "/usr/bin/git",
            arguments: ["init", "--quiet", fixture.root.appendingPathComponent(checkout).path]
        )
        let caller = CallGraphNode(id: id("caller"), name: "caller()", path: fixture.sourceFiles[0], state: .retained)
        let helper = CallGraphNode(id: id("helper"), name: "helper()", path: fixture.sourceFiles[0], state: .retained)
        let decoy = CallGraphNode(id: id("decoy"), name: "helper()", path: fixture.sourceFiles[1], state: .retained)
        let graph = CallGraph(nodes: [caller, helper, decoy], edges: [])
        let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)
        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
        ])
    }

    func testStandaloneAbsoluteCandidatesUseTheAnalyzedSourceDirectory() throws {
        for withTests in [false, true] {
            var sources = ["Lib.swift": "func caller() { helper() }\nfunc helper() {}"]
            if withTests {
                sources["Tests/Support.swift"] = "func testAnchor() {}"
            }
            let fixture = try Fixture(files: sources, checkout: "test/specs/loose")
            defer { fixture.remove() }
            let path = fixture.sourceFiles[0]
            let caller = CallGraphNode(id: id("caller"), name: "caller()", path: path, state: .retained)
            let helper = CallGraphNode(id: id("helper"), name: "helper()", path: path, state: .retained)
            let decoys = fixture.sourceFiles.dropFirst().map {
                CallGraphNode(id: id("test"), name: "helper()", path: $0, state: .retained)
            }
            let graph = CallGraph(nodes: [caller, helper] + decoys, edges: [])
            let enriched = try fixture.enricher.enrich(graph, sourceFiles: fixture.sourceFiles)
            XCTAssertEqual(enriched.edges, [
                CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
            ])
        }
    }
}
