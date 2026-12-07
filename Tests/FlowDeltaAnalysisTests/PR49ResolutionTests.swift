@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

final class PR49ResolutionTests: XCTestCase {
    func testReturnedRejectionsReachTheAwaitingCaller() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let cases = [
                ("adopt", "async function fail() { await 0; throw 0; }", "fail()", "Slow"),
                ("earlyRejection", "async function fail() { throw 0; }", "fail()", "Slow"),
                ("explicit", "async function fail() { await 0; throw 0; }", "await fail()", "Fast"),
                ("syncThrow", "function fail() { throw 0; }", "fail()", "Fast")
            ]
            let source = cases.map { name, body, result, _ in
                """
                async function \(name)() {
                    let item = new Slow();
                    \(body)
                    async function wrap() {
                        try { return \(result); } catch { item = new Fast(); }
                    }
                    async function observe() { try { await wrap(); } catch {} }
                    await observe();
                    return item.charge();
                }
                """
            }.joined(separator: "\n")
            let report = try script(source, language: language)
            for (name, _, _, type) in cases {
                assertCharge(report, name, type)
            }
        }
    }

    func testUnknownAwaitMayRejectButLiteralAwaitDoesNot() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let report = try script("""
            async function unknown(pending) {
                let item = new Slow();
                async function wrap() {
                    try { await pending; } catch { item = new Fast(); }
                }
                await wrap();
                return item.charge();
            }
            async function literal() {
                let item = new Slow();
                async function wrap() {
                    try { await 0; await undefined; } catch { item = new Fast(); }
                }
                await wrap();
                return item.charge();
            }
            """, language: language)
            assertCharge(report, "unknown", nil)
            assertCharge(report, "literal", "Slow")
        }
    }

    func testReturnedPromiseSettlesAfterTheSynchronousFinalizer() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let cases = [
                ("afterSuspension", "await 0; gate = true;", "gate ||= (item = new Fast());", "Fast"),
                ("beforeSuspension", "gate = true; await 0;", "gate ||= (item = new Fast());", "Slow"),
                ("replaceReturn", "await 0; gate = true;", "gate ||= (item = new Fast()); return 0;", "Fast"),
                ("finalizerAwaits", "await 0; gate = true;", "gate ||= (item = new Fast()); await 0;", "Fast")
            ]
            let source = cases.map { name, body, finalizer, _ in
                """
                async function \(name)() {
                    let item = new Slow();
                    async function wrap() {
                        let gate = false;
                        async function change() { \(body) }
                        function forward() { return change(); }
                        try { return forward(); } finally { \(finalizer) }
                    }
                    await wrap();
                    return item.charge();
                }
                """
            }.joined(separator: "\n")
            let report = try script(source, language: language)
            for (name, _, _, type) in cases {
                assertCharge(report, name, type)
            }
        }
    }

    func testSuspendingFinalizerAllowsDeferredWorkToRun() throws {
        let report = try script("""
        async function interleaved(pending) {
            let item = new Slow();
            let gate = false;
            async function later() { await pending; gate = true; }
            async function wrap() {
                try { return later(); } finally { await 0; gate ||= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        """)
        assertCharge(report, "interleaved", nil)
    }

    func testHoistedFunctionOverridesParameterAndArgumentsRemainsReachable() throws {
        let cases = [
            ("hoisted", "function invoke(cb) { function cb() {} cb(); }", "Slow"),
            ("ordinary", "function invoke(cb) { cb(); }", "Fast"),
            ("block", "function invoke(cb) { { function cb() {} } cb(); }", "Fast"),
            ("argumentsAlias", "function invoke(cb) { arguments[0](); }", nil),
            ("extraArgument", "function invoke() { arguments[0](); }", nil),
            ("arrowCapture", "function invoke(cb) { (() => arguments[0]())(); }", nil),
            ("ignored", "function invoke(cb) {}", "Slow"),
            ("shadowedArguments", "function invoke(cb, arguments) { arguments[0]; }", "Slow")
        ]
        let report = try script(cases.map { name, source, _ in
            """
            function \(name)() {
                let item = new Slow();
                new Promise(() => {
                    \(source)
                    invoke(() => { item = new Fast(); });
                });
                return item.charge();
            }
            """
        }.joined(separator: "\n"))
        for (name, _, type) in cases {
            assertCharge(report, name, type)
        }
    }

    func testUnsupportedArgumentsUsePreCallAndCalleeOutcomes() throws {
        let cases = [
            ("after", "gate = true; cb();", "gate &&= (item = new Fast());"),
            ("before", "cb(); gate = true;", "gate ||= (item = new Fast());"),
            ("throwing", "gate = true; cb(); throw 0;", "gate &&= (item = new Fast());")
        ]
        for language in [SourceLanguage.javascript, .typescript] {
            let report = try script(cases.map { name, body, effect in
                """
                function \(name)() {
                    let item = new Slow();
                    new Promise(() => {
                        let gate = false;
                        function invoke(cb = () => {}) { \(body) }
                        invoke(() => { \(effect) });
                    });
                    return item.charge();
                }
                """
            }.joined(separator: "\n"), language: language)
            for (name, _, _) in cases {
                assertCharge(report, name, nil)
            }
        }
    }

    func testRecurrentThrowAndSparseLoopOutcomes() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let report = try script("""
            function recurrent(flag) {
                let item = new Slow();
                new Promise(() => {
                    let gate = flag;
                    let check = () => true;
                    const fail = () => { throw 0; };
                    while (gate && check()) { gate = true; check = fail; }
                    item = new Fast();
                });
                return item.charge();
            }
            function noExit() {
                let item = new Slow();
                new Promise(() => {
                    let check = () => { throw 0; };
                    while (true && check()) {}
                    item = new Fast();
                });
                return item.charge();
            }
            function sparseIn() {
                let item = new Slow();
                new Promise(() => { for (const key in [,,]) { item = new Fast(); } });
                return item.charge();
            }
            function sparseOf() {
                let item = new Slow();
                new Promise(() => { for (const value of [,,]) { item = new Fast(); } });
                return item.charge();
            }
            function keysIn() {
                let item = new Slow();
                new Promise(() => { for (const key in [,1]) { item = new Fast(); } });
                return item.charge();
            }
            """, language: language)
            assertCharge(report, "recurrent", nil)
            assertCharge(report, "noExit", "Slow")
            assertCharge(report, "sparseIn", "Slow")
            assertCharge(report, "sparseOf", nil)
            assertCharge(report, "keysIn", nil)
        }
    }

    func testWideningKeepsTheAlternativeWhereTheWriteDidNotRun() throws {
        let steps = (0 ..< 18).map { "function step\($0)() { step\($0 + 1)(); }" }.joined(separator: "\n")
        let body = """
        function widen(flag) {
            let item = new Slow();
            new Promise(() => {
                let gate;
                \(steps)
                function step18() { if (flag) gate = true; }
                step0();
                gate ||= (item = new Fast());
            });
            return item.charge();
        }
        """
        try assertCharge(script(body), "widen", nil)
        let snapshot = SourceSnapshot(path: "effects.js", revision: .init("r"), language: .javascript, text: body)
        let parsed = try SourceAnalyzer().parse(snapshot, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "widen" })
        let statement = try XCTUnwrap(entity.body.children.first { $0.kind == "expression_statement" })
        let call = try XCTUnwrap(statement.children.first { $0.kind == "new_expression" })
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
        flow.collect(in: entity.body)
        var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: 1)
        let effects = replay.effects(
            of: call, closures: flow.callbacks(in: call), direct: .init(), arguments: [], overriding: [:]
        )
        XCTAssertTrue(effects.writes.contains { $0.location.name == "item" && $0.hint.type == "Fast" })
        XCTAssertTrue(effects.definite.isEmpty)
    }

    func testTaggedTemplatesPassTheTemplateObjectAndSubstitutions() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let report = try script("""
            function tagged() {
                let item = new Slow();
                new Promise(() => {
                    function tag(strings) { strings ||= (item = new Fast()); }
                    tag``;
                });
                return item.charge();
            }
            function ordinary() {
                let item = new Slow();
                new Promise(() => {
                    function tag(strings) { strings ||= (item = new Fast()); }
                    tag();
                });
                return item.charge();
            }
            function substitution() {
                let item = new Slow();
                new Promise(() => {
                    function tag(strings, apply) { apply(); }
                    tag`value ${() => { item = new Fast(); }}`;
                });
                return item.charge();
            }
            """, language: language)
            assertCharge(report, "tagged", "Slow")
            assertCharge(report, "ordinary", "Fast")
            assertCharge(report, "substitution", "Fast")
        }
    }

    func testPythonFinallyProvidesTheEffectiveModuleDefinition() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            def replaced(): pass
            try:
                def conditional(): pass
            except ImportError:
                pass
            finally:
                def ready(): pass
                def replaced(): pass

            if enabled:
                try:
                    pass
                finally:
                    def maybe(): pass

            def same_file(): ready()
            """),
            ("use.py", .python, "", """
            from lib import replaced, conditional, maybe
            import lib
            def bare(): replaced()
            def qualified(): lib.ready()
            def find_conditional(): conditional()
            def find_maybe(): maybe()
            """)
        ])
        for version in try [report, decoded(report)] {
            for (caller, line) in [("same_file", 6), ("bare", 7), ("qualified", 6)] {
                let node = try XCTUnwrap(target(
                    version,
                    caller: caller,
                    member: caller == "bare" ? "replaced" : "ready"
                ))
                XCTAssertEqual(node.path, "lib.py")
                XCTAssertEqual(node.range?.start.line, line)
            }
            XCTAssertEqual(target(version, caller: "find_conditional", member: "conditional")?.external, true)
            XCTAssertEqual(target(version, caller: "find_maybe", member: "maybe")?.external, true)
        }
    }

    func testPythonOrdinaryModuleDoesNotHaveImportableChildren() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", ""),
            ("pkg/holder.py", .python, "", """
            class Outer:
                class Client:
                    def save(self): pass
            """),
            ("pkg/holder/Outer.py", .python, "", """
            class Client:
                def save(self): pass
            """),
            ("use.py", .python, "", """
            from pkg.holder import Outer as Aliased
            import pkg.holder as holder
            def from_module(): return Aliased.Client().save()
            def into_temporary():
                value = Aliased.Client()
                return value.save()
            def qualified(): return holder.Outer.Client().save()
            def from_function():
                from pkg.holder import Outer
                return Outer.Client().save()
            """)
        ])
        for version in try [report, decoded(report)] {
            for caller in ["from_module", "into_temporary", "qualified", "from_function"] {
                let node = try XCTUnwrap(target(version, caller: caller, member: "save"))
                XCTAssertEqual(node.path, "pkg/holder.py", caller)
                XCTAssertEqual(node.range?.start.line, 2, caller)
            }
        }
    }

    func testPythonClassSuitesLoadButDoNotBindPackageNames() throws {
        for (firstImport, expected, line) in [
            ("    from .Outer import Client as Guard", "pkg/__init__.py", 7),
            ("    def deferred(self):\n        from .Outer import Client as Guard", "pkg/Outer.py", 1)
        ] {
            let report = try analyzeMembers([
                ("pkg/__init__.py", .python, "", """
                class Guard:
                    class Client:
                        def save(self): pass
                class Holder:
                \(firstImport)
                class Outer:
                    class Client:
                        def save(self): pass
                from .Outer import Client as Again
                """),
                ("pkg/Outer.py", .python, "", """
                class Client:
                    def save(self): pass
                """),
                ("use.py", .python, "", """
                from pkg import Guard, Outer
                def use_guard(): return Guard.Client().save()
                def use_module():
                    item = Outer.Client()
                    return item.save()
                def use_function():
                    from pkg import Outer
                    return Outer.Client().save()
                """)
            ])
            for version in try [report, decoded(report)] {
                for caller in ["use_module", "use_function"] {
                    let node = try XCTUnwrap(target(version, caller: caller, member: "save"))
                    XCTAssertEqual(node.path, expected, caller)
                    XCTAssertEqual(node.range?.start.line, line, caller)
                }
                let guardTarget = try XCTUnwrap(target(version, caller: "use_guard", member: "save"))
                XCTAssertEqual(guardTarget.path, "pkg/__init__.py")
                XCTAssertEqual(guardTarget.range?.start.line, 2)
                XCTAssertEqual(
                    MemberReferences.references(in: version.files),
                    MemberReferences.references(in: report.files)
                )
            }
        }
    }

    private func script(
        _ source: String, language: SourceLanguage = .javascript
    ) throws -> RevisionFlowDeltaReport {
        let path = language == .typescript ? "effects.ts" : "effects.js"
        return try analyzeMembers([(path, language, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        \(source)
        """)])
    }

    private func assertCharge(
        _ report: RevisionFlowDeltaReport,
        _ caller: String,
        _ type: String?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let edges = callEdges(in: report, from: [caller]).filter { $0.contains("charge") }
        let expected = type.map { "\(caller) -> \($0).charge receiver added" } ?? "\(caller) -> ?charge - added"
        XCTAssertEqual(edges, [expected], file: file, line: line)
    }

    private func target(_ report: RevisionFlowDeltaReport, caller: String, member: String) -> CallGraphNode? {
        guard let graph = report.callGraph else { return nil }
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        return graph.edges.compactMap { edge in
            nodes[edge.caller]?.name == caller + "()" ? nodes[edge.callee] : nil
        }.first { $0.name.contains(member) }
    }

    private func decoded(_ report: RevisionFlowDeltaReport) throws -> RevisionFlowDeltaReport {
        try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
    }
}
