@testable import FlowDeltaCore
import XCTest

final class PR44FollowupResolutionTests: XCTestCase {
    // MARK: Python

    func testPythonClosuresKeepStableCapturesAndForgetRebindings() throws {
        let report = try analyzeMembers([
            ("pkg/panel.py", .python, "", """
            class Panel:
                @staticmethod
                def create(): pass
            """),
            ("pkg/client.py", .python, "", """
            class Panel:
                @staticmethod
                def create(): pass
            class Slow:
                def charge(self): pass
            class Fast:
                def charge(self): pass
            class S:
                def run(self, xs):
                    return sorted(xs, key=lambda i: self.score(i))
                def score(self, i): pass
            def outer():
                from .panel import Panel
                def inner():
                    Panel.create()
                inner()
            def late():
                item = Slow()
                cb = lambda: item.charge()
                item = Fast()
                cb()
            def stable():
                item = Fast()
                def reader():
                    item.charge()
                reader()
            def rebound():
                item = Fast()
                def stale():
                    item.charge()
                item = Slow()
                stale()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["stable", "reader", "stale"]).filter { $0.contains("charge") }, [
            "reader -> Fast.charge receiver added", "stale -> ?charge - added"
        ])
        // A lambda's calls are its function's member reads.
        let references = MemberReferences.references(in: report.files)
        let run = try changedEntityID("run", in: "S", of: report)
        let score = try changedEntityID("score", in: "S", of: report)
        XCTAssertTrue(references.contains { $0.user == run && $0.definer == score && $0.member == "score" })
        let late = try changedEntityID("late", in: report)
        XCTAssertFalse(references.contains { $0.user == late && $0.member == "charge" })
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let creates = graph.edges.filter { byID[$0.caller]?.name.hasPrefix("inner") == true }
            .filter { byID[$0.callee]?.name.hasPrefix("Panel.create") == true }
        XCTAssertEqual(creates.count, 1)
        XCTAssertEqual(creates.first.flatMap { byID[$0.callee]?.path }, "pkg/panel.py")
        XCTAssertEqual(creates.first?.resolution, .receiver)
    }

    func testPythonImportRootMustNotFollowAnAttributeAccess() throws {
        let report = try analyzeMembers([
            ("pkg/widgets.py", .python, "", """
            class Panel:
                @staticmethod
                def create(): pass
            """),
            ("pkg/use.py", .python, "", """
            def factory(): pass
            def build():
                from .widgets import Panel
                factory().Panel.create()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["build"]).filter { $0.contains("create") }, [
            "build -> ?create - added"
        ])
    }

    func testNestedPythonReturnAnnotationsDoNotTypeBareCalls() throws {
        let report = try analyzeMembers([("factory.py", .python, "", """
        class Fake:
            def save(self): pass
        def hidden():
            def make() -> Fake:
                return Fake()
            return make
        def client():
            make().save()
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["client"]).filter { $0.contains("save") }, [
            "client -> ?save - added"
        ])
    }

    // MARK: JavaScript and TypeScript

    func testNestedScriptParametersKeepNameEvidenceBesideLocalClasses() throws {
        let report = try analyzeMembers([("list.ts", .typescript, "", """
        class Store { save() {} }
        declare function load(): unknown
        export function list(el: { className: string }) {
            function persist(store) { store.save() }
            el.className = 'x'
            persist(null)
        }
        export function build(store: unknown) {
            class Local { run() {} }
            function keep(store) { store.save() }
            function fresh() { const store = load(); store.save() }
            keep(null)
            fresh()
            return new Local()
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["persist", "keep", "fresh"]).filter { $0.contains("save") }, [
            "fresh -> Store.save receiver added",
            "keep -> Store.save receiver added",
            "persist -> Store.save receiver added"
        ])
    }

    func testWholeRequireFallsBackToModuleFunctionsUnlessTheSurfaceIsKnown() throws {
        let report = try analyzeMembers([
            ("umd.js", .javascript, "", """
            (function (root, f) { if (typeof exports === 'object') module.exports = f() })(this, function () {
                function foo() {}
                return { foo }
            })
            """),
            ("closed.js", .javascript, "", """
            function foo() {}
            function bar() {}
            module.exports = { foo };
            """),
            ("use.js", .javascript, "", """
            const umd = require('./umd')
            const closed = require('./closed')
            export function a() { umd.foo() }
            export function b() { closed.bar() }
            export function c() { closed.foo() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["a", "b", "c"]), [
            "a -> foo direct added", "b -> ?bar - added", "c -> foo direct added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let resolved = graph.edges.compactMap { edge -> String? in
            guard let caller = byID[edge.caller]?.name, ["a()", "b()", "c()"].contains(caller),
                  let path = byID[edge.callee]?.path else { return nil }
            return "\(caller) -> \(path)"
        }
        XCTAssertEqual(resolved.sorted(), ["a() -> umd.js", "c() -> closed.js"])
    }
}
