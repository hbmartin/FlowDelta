@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

final class PR48ResolutionTests: XCTestCase {
    func testFinalizersApplyToEveryExitAndCanReplaceATransfer() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let report = try script("""
            function returning() {
                let item = new Slow();
                new Promise(() => {
                    let cb = () => { item = new Fast(); };
                    function reset() { try { return; } finally { cb = () => {}; } }
                    reset(); cb();
                });
                item.charge();
            }
            function breaking() {
                let item = new Slow();
                new Promise(() => {
                    let cb = () => { item = new Fast(); };
                    out: { try { break out; } finally { cb = () => {}; } }
                    cb();
                });
                item.charge();
            }
            function continuing() {
                let item = new Slow();
                new Promise(() => {
                    let cb = () => { item = new Fast(); };
                    out: for (let again = true; again; again = false) {
                        try { continue out; } finally { cb = () => {}; }
                    }
                    cb();
                });
                item.charge();
            }
            function throwing() {
                let item = new Slow();
                new Promise(() => {
                    let cb = () => { item = new Fast(); };
                    function reset() { try { throw 0; } finally { cb = () => {}; } }
                    try { reset(); } catch { cb(); }
                });
                item.charge();
            }
            function overriding() {
                let item = new Slow();
                new Promise(() => {
                    function reset() { try { throw 0; } finally { return; } }
                    reset();
                    item = new Fast();
                });
                item.charge();
            }
            """, language: language)
            XCTAssertEqual(
                charges(report, callers: ["breaking", "continuing", "overriding", "returning", "throwing"]),
                [
                    "breaking -> Slow.charge receiver added", "continuing -> Slow.charge receiver added",
                    "overriding -> Fast.charge receiver added", "returning -> Slow.charge receiver added",
                    "throwing -> Slow.charge receiver added"
                ],
                "\(language)"
            )
        }
    }

    func testKnownNonReturningHelperStopsReplayAndKeepsEarlierEffects() throws {
        let report = try script("""
        function blocked() {
            let item = new Slow();
            new Promise(() => {
                function spin() { while (true) {} }
                spin();
                item = new Fast();
            });
            item.charge();
        }
        function wroteBeforeStop() {
            let item = new Slow();
            new Promise(() => {
                function spin() { item = new Fast(); while (true) {} }
                spin();
            });
            item.charge();
        }
        function returnsNormally() {
            let item = new Slow();
            new Promise(() => {
                function done() { return; }
                done();
                item = new Fast();
            });
            item.charge();
        }
        function yieldsPromise() {
            let item = new Slow();
            new Promise(() => {
                async function done() { await new Promise(() => {}); }
                done();
                item = new Fast();
            });
            item.charge();
        }
        """)
        XCTAssertEqual(charges(report, callers: ["blocked", "returnsNormally", "wroteBeforeStop", "yieldsPromise"]), [
            "blocked -> Slow.charge receiver added", "returnsNormally -> Fast.charge receiver added",
            "wroteBeforeStop -> ?charge - added", "yieldsPromise -> Fast.charge receiver added"
        ])
    }

    func testCallbackParametersAreEvaluatedAndInvokedInOrder() throws {
        let report = try script("""
        function beforeMutation() {
            let item = new Slow();
            new Promise(() => {
                let gate = false;
                function invoke(cb) { cb(); gate = true; }
                invoke(() => { gate ||= (item = new Fast()); });
            });
            item.charge();
        }
        function afterMutation() {
            let item = new Slow();
            new Promise(() => {
                let gate = false;
                function invoke(cb) { gate = true; cb(); }
                invoke(() => { gate ||= (item = new Fast()); });
            });
            item.charge();
        }
        function snapshot() {
            let item = new Slow();
            new Promise(() => {
                let cb = () => { item = new Fast(); };
                function invoke(first, second) { first(); second(); }
                invoke(cb, cb = () => {});
            });
            item.charge();
        }
        function unsupportedCalleeThrows() {
            let item = new Slow();
            new Promise(() => {
                let gate = false;
                function invoke(cb = () => {}) { cb(); gate = true; throw 0; }
                try { invoke(() => { gate ||= (item = new Fast()); }); } catch {}
            });
            item.charge();
        }
        function unknown(maybe) {
            let item = new Slow();
            new Promise(() => { maybe(() => { item = new Fast(); }); });
            item.charge();
        }
        """)
        let callers: Set = ["afterMutation", "beforeMutation", "snapshot", "unknown", "unsupportedCalleeThrows"]
        XCTAssertEqual(charges(report, callers: callers), [
            "afterMutation -> Slow.charge receiver added", "beforeMutation -> Fast.charge receiver added",
            "snapshot -> Fast.charge receiver added", "unknown -> ?charge - added",
            "unsupportedCalleeThrows -> ?charge - added"
        ])
    }

    func testAwaitFollowsReturnedPromisesAndValueProducingOperands() throws {
        for language in [SourceLanguage.javascript, .typescript] {
            let report = try script("""
            async function wrapper() {
                let item = new Slow();
                async function change() { await 0; item = new Fast(); }
                const arrow = async () => change();
                async function wrap() { return arrow(); }
                await wrap();
                item.charge();
            }
            async function commented() {
                let item = new Slow();
                async function change() { await 0; item = new Fast(); }
                await /* comment */ change();
                item.charge();
            }
            async function sequence() {
                let item = new Slow();
                async function change() { await 0; item = new Fast(); }
                await (0, (0, change()));
                item.charge();
            }
            async function discarded() {
                let item = new Slow();
                async function change() { await new Promise(() => {}); item = new Fast(); }
                async function wrap() { change(); }
                await wrap();
                await (change(), 0);
                item.charge();
            }
            function executor() {
                let item = new Slow();
                new Promise(async () => { try { await 0; } finally { item = new Fast(); } });
                item.charge();
            }
            """, language: language)
            let callers: Set = ["commented", "discarded", "executor", "sequence", "wrapper"]
            let expected = [
                "commented -> Fast.charge receiver added", "discarded -> Slow.charge receiver added",
                "executor -> Slow.charge receiver added", "sequence -> Fast.charge receiver added",
                "wrapper -> Fast.charge receiver added"
            ]
            XCTAssertEqual(charges(report, callers: callers), expected, "\(language)")
        }
    }

    func testReturningAPromiseThroughAFinalizerUsesTheFinalizerState() throws {
        let report = try script("""
        async function finalizingWrapper() {
            let item = new Slow();
            let gate = true;
            async function change() { await 0; gate ||= (item = new Fast()); }
            function forward() { return change(); }
            async function wrap() { try { return forward(); } finally { gate = false; } }
            await wrap();
            item.charge();
        }
        """)
        XCTAssertEqual(
            charges(report, callers: ["finalizingWrapper"]),
            ["finalizingWrapper -> Fast.charge receiver added"]
        )
    }

    func testBareLetInitializationAndSparseArrayReplay() throws {
        let report = try script("""
        function initialized() {
            let item = new Slow();
            new Promise(() => { let local; local = 1; item = new Fast(); });
            item.charge();
        }
        function beforeDeclaration() {
            let item = new Slow();
            new Promise(() => { local = 1; let local; item = new Fast(); });
            item.charge();
        }
        function immutable() {
            let item = new Slow();
            new Promise(() => { const local = 0; local = 1; item = new Fast(); });
            item.charge();
        }
        function sparse() {
            let item = new Slow();
            new Promise(() => { for (const x of [,]) { item = new Fast(); } });
            item.charge();
        }
        function empty() {
            let item = new Slow();
            new Promise(() => { for (const x of [/* empty */]) { item = new Fast(); } });
            item.charge();
        }
        """, language: .typescript)
        XCTAssertEqual(charges(report, callers: ["beforeDeclaration", "empty", "immutable", "initialized", "sparse"]), [
            "beforeDeclaration -> Slow.charge receiver added", "empty -> Slow.charge receiver added",
            "immutable -> Slow.charge receiver added", "initialized -> Fast.charge receiver added",
            "sparse -> ?charge - added"
        ])
    }

    func testWideningInspectsEachWriteFreeInvocationOnce() throws {
        for count in [50, 100] {
            let functions = (0 ..< count).map { "function step\($0)() { step\($0 + 1)(); }" }.joined(separator: "\n")
            let snapshot = SourceSnapshot(path: "chain.js", revision: .init("r"), language: .javascript, text: """
            function outer() {
                new Promise(() => { step0(); });
                \(functions)
                function step\(count)() {}
            }
            """)
            let file = try SourceAnalyzer().parse(snapshot, limits: .default)
            let entity = try XCTUnwrap(file.entities.first { $0.name == "outer" })
            let statement = try XCTUnwrap(entity.body.children.first { $0.kind == "expression_statement" })
            let call = try XCTUnwrap(statement.children.first { $0.kind == "new_expression" })
            var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
            flow.collect(in: entity.body)
            var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: 1)
            let effects = replay.effects(
                of: call, closures: flow.callbacks(in: call), direct: .init(), arguments: [], overriding: [:]
            )
            XCTAssertEqual(replay.wideningInvocationInspections, count + 1)
            XCTAssertTrue(effects.writes.isEmpty)
            XCTAssertTrue(effects.definite.isEmpty)
        }
    }

    func testPythonImportsUseTheFinalDefinitionInLiveAndSavedPlans() throws {
        let report = try analyzeMembers([
            ("a_use.py", .python, "", """
            from z_lib import work, rebound, maybe
            import z_lib
            def bare(): work()
            def qualified(): z_lib.work()
            def stale(): rebound()
            def uncertain(): maybe()
            """),
            ("z_lib.py", .python, "", """
            def work(): return 1
            def work(): return 2
            def rebound(): pass
            rebound = None
            if flag:
                def maybe(): pass
            """)
        ]).with(concerns: nil)
        for version in try [report, decoded(report)] {
            for caller in ["bare()", "qualified()"] {
                let target = try XCTUnwrap(targets(version, caller: caller).first)
                XCTAssertEqual(target.path, "z_lib.py")
                XCTAssertEqual(target.range?.start.line, 1)
            }
            for caller in ["stale()", "uncertain()"] {
                XCTAssertEqual(targets(version, caller: caller).map(\.external), [true])
            }
            let plan = FlowStackPlanner.plan(version, alignment: .files)
            XCTAssertEqual(plan.slices.map(\.title), ["Changes in `z_lib.py`", "Changes in `a_use.py`"])
            XCTAssertEqual(plan.edges.flatMap(\.dependencies).filter { $0.reason == .call }.count, 2)
        }
    }

    func testPythonPackageBindingChangesReceiverAcrossRevisions() throws {
        let initializer = """
        class Outer:
            class Client:
                def save(self): return 1
        """
        let call = """
        def use():
            from pkg import Outer
            client = Outer.Client()
            client.save()
        """
        let submodule = """
        class Client:
            def save(self): return 2
        """
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, initializer, initializer + "\nfrom .Outer import Client as Other\n"),
            ("pkg/Outer.py", .python, submodule, submodule),
            ("use.py", .python, call, call)
        ])
        XCTAssertEqual(
            targets(report, caller: "use()").filter { $0.name.contains("save") }.compactMap(\.path).sorted(),
            ["pkg/Outer.py", "pkg/__init__.py"]
        )
        let saved = try decoded(report)
        XCTAssertEqual(MemberReferences.references(in: saved.files), MemberReferences.references(in: report.files))

        let fresh = try analyzeMembers([
            ("pkg/__init__.py", .python, "", initializer + "\nif enabled:\n    from .Outer import Client as Other\n"),
            ("pkg/Outer.py", .python, "", submodule),
            ("use.py", .python, "", call)
        ])
        XCTAssertEqual(targets(fresh, caller: "use()").filter { $0.name.contains("save") }.map(\.external), [true])

        let restored = try analyzeMembers([
            (
                "pkg/__init__.py",
                .python,
                "",
                "from .Outer import Client as Other\n" + initializer
                    + "\nfrom .Outer import Client as Again\n"
            ),
            ("pkg/Outer.py", .python, "", submodule),
            ("use.py", .python, "", call)
        ])
        XCTAssertEqual(
            targets(restored, caller: "use()").filter { $0.name.contains("save") }.compactMap(\.path),
            ["pkg/__init__.py"]
        )
    }

    func testCommonJSParameterDefaultsCanRebindTheOuterExport() throws {
        let report = try analyzeMembers([
            ("default.cjs", .javascript, "", """
            (function () {
                function run() {}
                function replacement() {}
                ((value = (run = replacement)) => { var run; })();
                module.exports = run;
            })();
            """),
            ("body.cjs", .javascript, "", """
            (function () {
                function run() {}
                function replacement() {}
                (() => { var run; run = replacement; })();
                module.exports = run;
            })();
            """),
            ("use.cjs", .javascript, "", """
            const changed = require('./default.cjs');
            const safe = require('./body.cjs');
            function modified() { changed(); }
            function untouched() { safe(); }
            """)
        ])
        XCTAssertEqual(targets(report, caller: "modified()").map(\.external), [true])
        XCTAssertEqual(targets(report, caller: "untouched()").compactMap(\.path), ["body.cjs"])
    }

    func testConcernRoundTripKeepsUniqueMembersAndLinks() throws {
        let report = try analyzeMembers([("duplicates.js", .javascript, """
        function duplicated(){ oldHelper(); throw new Error("gone"); }
        function duplicated(){ newHelper(); return 105 * 114 + (122 << 59) / 143; }
        function oldHelper() { return 53; }
        """, """
        function duplicated(){ newHelper(); return 105 * 114 + (122 << 58) / 143; }
        function newHelper() { return 13; }
        """)])
        for version in try [report, decoded(report)] {
            let concern = try XCTUnwrap(version.concerns?.first { $0.title.contains("duplicated") })
            XCTAssertEqual(concern.title, "`duplicated` and 1 related change")
            XCTAssertEqual(concern.memberIDs.count, 2)
            XCTAssertEqual(Set(concern.memberIDs).count, 2)
            XCTAssertEqual(concern.links.map(\.reason), [.call])
            XCTAssertEqual(version.callGraph?.nodes.filter { $0.name == "duplicated()" }.count, 2)
        }
    }

    func testIdentityScanStopsBeforeVisitingTheRestOfTheChanges() throws {
        let report = try analyzeMembers([(
            "files.js",
            .javascript,
            "",
            (0 ..< 20).map { "function named\($0)() {}" }.joined(separator: "\n")
        )])
        var checkpoints = 0
        let graph = CallGraphBuilder().build(files: report.files, pythonImports: .init()) {
            checkpoints += 1
            return checkpoints == 5
        }
        XCTAssertEqual(checkpoints, 5)
        XCTAssertTrue(graph.nodes.isEmpty)
        XCTAssertTrue(graph.edges.isEmpty)
        var checkedChanges = 0
        XCTAssertNil(CallNodeIdentity.assigned(in: report.files) {
            checkedChanges += 1
            return checkedChanges == 4
        })
        XCTAssertEqual(checkedChanges, 4)
    }

    private func script(_ body: String, language: SourceLanguage = .javascript) throws -> RevisionFlowDeltaReport {
        let path = language == .typescript ? "effects.ts" : "effects.js"
        return try analyzeMembers([(path, language, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        \(body)
        """)])
    }

    private func charges(_ report: RevisionFlowDeltaReport, callers: Set<String>) -> [String] {
        callEdges(in: report, from: callers).filter { $0.contains("charge") }
    }

    private func targets(_ report: RevisionFlowDeltaReport, caller: String) -> [CallGraphNode] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        return graph.edges.compactMap { nodes[$0.caller]?.name == caller ? nodes[$0.callee] : nil }
    }

    private func decoded(_ report: RevisionFlowDeltaReport) throws -> RevisionFlowDeltaReport {
        try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
    }
}
