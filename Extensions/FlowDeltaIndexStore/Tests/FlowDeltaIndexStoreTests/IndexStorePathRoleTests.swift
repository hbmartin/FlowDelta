import FlowDeltaCore
import FlowDeltaIndexStore
import Foundation
import XCTest

/// How the test role of callers and callees is judged, and that standalone files are corroborated before any match.
final class IndexStorePathRoleTests: XCTestCase {
    private typealias Fixture = IndexStoreFixture

    private func id(_ value: String) -> StableID {
        StableID(namespace: "test", components: [value])
    }

    private func fixture(_ files: [String: String]) throws -> Fixture {
        let fixture = try Fixture(files: files)
        addTeardownBlock { fixture.remove() }
        return fixture
    }

    func testTestOnlyStandaloneCallerCanMatchAnUnanalyzedHelper() throws {
        for (callerDir, helperDir) in [
            ("Tests", "Tests"),
            ("Tests/Suite", "Tests/Support"),
            ("Tests", "IntegrationTests")
        ] {
            let fixture = try Fixture(files: [
                "\(callerDir)/Caller.swift": "func caller() { helper() }",
                "\(helperDir)/Helper.swift": "func helper() {}"
            ])
            defer { fixture.remove() }
            let callerPath = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/Caller.swift") })
            let helperPath = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/Helper.swift") })
            let caller = CallGraphNode(id: id("subsetCaller"), name: "caller()", path: callerPath, state: .retained)
            let helper = CallGraphNode(id: id("subsetHelper"), name: "helper()", path: helperPath, state: .retained)
            let enriched = try fixture.enricher.enrich(
                CallGraph(nodes: [caller, helper], edges: []), sourceFiles: [callerPath]
            )
            XCTAssertEqual(enriched.edges, [
                CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
            ])
        }
    }

    func testAbsoluteTestCallerOutsideACheckoutStillMatchesTestHelpersByName() throws {
        let fixture = try Fixture(
            files: ["Tests/CallerTests.swift": "func caller() { helper() }\nfunc helper() {}"],
            checkout: "proj"
        )
        defer { fixture.remove() }
        let path = try XCTUnwrap(fixture.sourceFiles.first)
        let caller = Fixture.node(id("caller"), "caller()", path: path, lines: 0 ... 0, state: .retained)
        let helper = CallGraphNode(id: id("helper"), name: "helper()", path: path, state: .retained)
        let enriched = try fixture.enricher.enrich(
            CallGraph(nodes: [caller, helper], edges: []), sourceFiles: fixture.sourceFiles
        )
        XCTAssertEqual(enriched.edges, [
            CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
        ])
    }

    func testCheckoutUnderATestNamedDirectoryJudgesCallerAndCalleeAlike() throws {
        for initialized in [false, true] {
            let fixture = try Fixture(
                files: ["App.swift": "func caller() { helper() }\nfunc helper() {}"],
                checkout: "test/specs"
            )
            defer { fixture.remove() }
            if initialized {
                try Fixture.run(
                    "/usr/bin/git",
                    arguments: ["init", "--quiet", fixture.root.appendingPathComponent("test/specs").path]
                )
            }
            let path = try XCTUnwrap(fixture.sourceFiles.first)
            let caller = Fixture.node(id("caller"), "caller()", path: path, lines: 0 ... 0, state: .retained)
            let helper = CallGraphNode(id: id("helper"), name: "helper()", path: path, state: .retained)
            let enriched = try fixture.enricher.enrich(
                CallGraph(nodes: [caller, helper], edges: []), sourceFiles: fixture.sourceFiles
            )
            let expected = [
                CallGraphEdge(caller: caller.id, callee: helper.id, state: .retained, resolution: .name)
            ]
            XCTAssertEqual(enriched.edges, expected, "git checkout: \(initialized)")
        }
    }

    func testAbsoluteProductionCallerOutsideACheckoutCannotMatchATestHelper() throws {
        let fixture = try Fixture(
            files: ["App.swift": "func caller() { helper() }", "Tests/Helper.swift": "func helper() {}"],
            checkout: "proj"
        )
        defer { fixture.remove() }
        let app = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/App.swift") })
        let tests = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/Helper.swift") })
        let caller = Fixture.node(id("caller"), "caller()", path: app, lines: 0 ... 0, state: .retained)
        let helper = CallGraphNode(id: id("helper"), name: "helper()", path: tests, state: .retained)
        let enriched = try fixture.enricher.enrich(CallGraph(nodes: [caller, helper], edges: []), sourceFiles: [app])
        XCTAssertFalse(enriched.edges.contains { $0.callee == helper.id })
        XCTAssertEqual(enriched.edges.map(\.resolution), [.index])
    }

    func testStandaloneDirectoryNameDoesNotMakeProductionCodeTestCode() throws {
        for checkout in ["specs", "tests", "project"] {
            let fixture = try Fixture(files: [
                "App.swift": "func caller() { helper() }\nfunc helper() {}",
                "Tests/Anchor.swift": "func helper(_ value: Int = 0) {}"
            ], checkout: checkout)
            defer { fixture.remove() }
            let app = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/App.swift") })
            let tests = try XCTUnwrap(fixture.sourceFiles.first { $0.hasSuffix("/Anchor.swift") })
            let caller = Fixture.node(id("caller"), "caller()", path: app, lines: 0 ... 0, state: .retained)
            let production = CallGraphNode(id: id("production"), name: "helper()", path: app, state: .retained)
            let test = CallGraphNode(id: id("test"), name: "helper()", path: tests, state: .retained)
            let enriched = try fixture.enricher.enrich(
                CallGraph(nodes: [caller, production, test], edges: []), sourceFiles: fixture.sourceFiles
            )
            let expected = CallGraphEdge(caller: caller.id, callee: production.id, state: .retained, resolution: .name)
            XCTAssertEqual(enriched.edges, [expected], checkout)
        }
    }

    func testCorroboratedFilesResolveCallsTheSameInEitherOrder() throws {
        for (first, second) in [("x", "y"), ("y", "x")] {
            let fixture = try fixture([
                "Run.swift": "func first() { \(first)() }\nfunc second() { \(second)() }",
                "Lib.swift": "func x() {}\nfunc y() {}"
            ])
            let graph = CallGraph(nodes: [
                Fixture.node(id("first"), "first()", path: "Run.swift", lines: 0 ... 0),
                Fixture.node(id("second"), "second()", path: "Run.swift", lines: 1 ... 1),
                Fixture.node(id("y"), "y()", path: "Lib.swift", lines: 1 ... 1)
            ], edges: [])
            let sources = fixture.sourceFiles.filter { $0.hasSuffix("/Run.swift") }
            let enriched = try fixture.enricher.enrich(graph, sourceFiles: sources)
            let names = Dictionary(uniqueKeysWithValues: enriched.nodes.map { ($0.id, $0.name) })
            let calls = Set(enriched.edges.map { edge in
                "\(names[edge.caller] ?? "?") -> \(names[edge.callee] ?? "?") \(edge.resolution.map { "\($0)" } ?? "-")"
            })
            let callerOfX = first == "x" ? "first()" : "second()"
            let callerOfY = first == "y" ? "first()" : "second()"
            XCTAssertEqual(calls, ["\(callerOfX) -> x() index", "\(callerOfY) -> y() index"], "x called \(callerOfX)")
            XCTAssertTrue(enriched.nodes.contains { $0.name == "x()" && $0.external })
        }
    }
}
