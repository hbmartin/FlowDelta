@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import Foundation
import XCTest

final class PR47ResolutionTests: XCTestCase {
    func testAwaitedCallsReplayThroughSuspensionButExecutorsStopAtTheirPrefix() throws {
        let report = try analyzeMembers([("effects.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        async function arrow() {
            let item = new Slow();
            const update = async () => { await 0; item = new Fast(); };
            await (update());
            item.charge();
        }
        async function declaration() {
            let item = new Slow();
            async function inner() { await 0; item = new Fast(); }
            async function update() { await inner(); }
            await update();
            item.charge();
        }
        function executor() {
            let item = new Slow();
            new Promise(async () => { await 0; item = new Fast(); });
            item.charge();
        }
        """)])
        XCTAssertEqual(charges(in: report, from: ["arrow", "declaration", "executor"]), [
            "arrow -> Fast.charge receiver added", "declaration -> Fast.charge receiver added",
            "executor -> Slow.charge receiver added"
        ])
    }

    func testCallbackReplaySavesCalleeAndReadsCapturesAfterArguments() throws {
        let report = try analyzeMembers([("effects.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function executor() {
            let item = new Slow(), gate = false;
            new Promise(() => {
                let cb = () => { gate ||= (item = new Fast()); };
                cb(cb = () => {}, gate = false);
            });
            item.charge();
        }
        function argumentChangesCapture() {
            let item = new Slow(), gate = false;
            new Promise(() => {
                let cb = () => { gate ||= (item = new Fast()); };
                cb(cb = () => {}, gate = true);
            });
            item.charge();
        }
        function loop(flag) {
            let item = new Slow();
            let cb = () => { item = new Fast(); };
            while (flag) {
                new Promise(() => { cb(cb = () => {}); });
                item.charge();
                break;
            }
        }
        """)])
        XCTAssertEqual(charges(in: report, from: ["executor", "argumentChangesCapture", "loop"]), [
            "argumentChangesCapture -> Slow.charge receiver added",
            "executor -> Fast.charge receiver added", "loop -> Fast.charge receiver added"
        ])
    }

    func testCallbackLoopReplaysIterationTargetsAndOnlyIncrementsFromBackEdges() throws {
        let report = try analyzeMembers([("loops.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function forOf(values) {
            let item = new Slow();
            new Promise(() => { for (item of values) {} });
            item.charge();
        }
        function empty() {
            let item = new Slow();
            new Promise(() => { for (item of []) {} });
            item.charge();
        }
        function skipsIncrement(flag) {
            let item = new Slow();
            new Promise(() => {
                let cb = () => { item = new Fast(); };
                for (; flag; cb = () => {}) { cb(); break; }
            });
            item.charge();
        }
        function runsIncrement() {
            let item = new Slow();
            new Promise(() => {
                let gate = true;
                for (; gate; item = new Fast()) { gate = false; continue; }
            });
            item.charge();
        }
        function loopCarried(flag) {
            let item = new Slow();
            new Promise(() => {
                let cb = () => {};
                while (flag) {
                    cb();
                    cb = () => {};
                    cb = () => { item = new Fast(); };
                }
            });
            item.charge();
        }
        """)])
        let results = charges(in: report, from: ["forOf", "empty", "skipsIncrement", "runsIncrement", "loopCarried"])
        XCTAssertTrue(results.contains("forOf -> ?charge - added"))
        XCTAssertTrue(results.contains("empty -> Slow.charge receiver added"))
        XCTAssertTrue(results.contains("skipsIncrement -> ?charge - added"))
        XCTAssertTrue(results.contains("loopCarried -> ?charge - added"))
        XCTAssertTrue(results.contains("runsIncrement -> Fast.charge receiver added")
            || results.contains("runsIncrement -> ?charge - added"))
    }

    func testReplayBudgetRetainsTransitiveWritesWithoutMarkingThemDefinite() throws {
        let source = SourceSnapshot(path: "effects.js", revision: .init("r"), language: .javascript, text: """
        function run() {
            let item = new Slow();
            new Promise(() => { change(); change(); });
            function change() { item = new Fast(); }
        }
        """)
        let analysis = try SourceAnalyzer().parse(source, limits: .default)
        let entity = try XCTUnwrap(analysis.entities.first { $0.name == "run" })
        let statement = try XCTUnwrap(entity.body.children.first { $0.kind == "expression_statement" })
        let call = try XCTUnwrap(statement.children.first { $0.kind == "new_expression" })
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
        flow.collect(in: entity.body)
        var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: 1)
        let effects = replay.effects(
            of: call,
            closures: flow.callbacks(in: call),
            direct: .init(),
            arguments: [],
            overriding: [:]
        )
        XCTAssertEqual(effects.writes.filter { $0.location.name == "item" }.map(\.hint.type), ["Fast"])
        XCTAssertTrue(effects.definite.isEmpty)
    }

    func testRepeatedGoInitKeepsRequiredHelperOrderingInSavedReports() throws {
        let report = try analyzeMembers([
            ("a.go", .go, "package example\nfunc init() {}\nfunc init() {}", """
            package example
            func init() { Added() }
            func init() {}
            """),
            ("b.go", .go, "package example", "package example\nfunc Added() {}")
        ]).with(concerns: nil)
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = graph.nodes.filter { $0.name == "init()" }
        XCTAssertEqual(Set(nodes.map(\.id)).count, 2)
        let caller = try XCTUnwrap(nodes.first { $0.range?.start.line == 1 })
        let helper = try XCTUnwrap(graph.nodes.first { $0.name == "Added()" })
        XCTAssertTrue(graph.edges.contains(CallGraphEdge(
            caller: caller.id, callee: helper.id, state: .added, resolution: .direct
        )))

        let saved = try decoded(report)
        let dependent = try changedEntityID("init", in: report)
        let prerequisite = try changedEntityID("Added", in: report)
        for version in [report, saved] {
            let plan = FlowStackPlanner.plan(version)
            XCTAssertTrue(plan.edges.flatMap(\.dependencies).contains(FlowStackDependency(
                prerequisite: prerequisite, dependent: dependent, reason: .call
            )))
            XCTAssertEqual(plan.slices.map(\.title), ["Changes in `b.go`", "Changes in `a.go`"])
        }
    }

    func testCancelledTaskKeepsDependenciesFromCompleteDecodedReport() async throws {
        let report = try analyzeMembers([
            ("caller.go", .go, "package example", "package example\nfunc Caller() { Helper() }"),
            ("helper.go", .go, "package example", "package example\nfunc Helper() {}")
        ]).with(concerns: nil)
        let saved = try decoded(report)
        let expected = FlowStackPlanner.plan(saved)
        XCTAssertTrue(expected.edges.flatMap(\.dependencies).contains { $0.reason == .call })
        let actual = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return FlowStackPlanner.plan(saved)
        }.value
        XCTAssertEqual(actual, expected)
    }

    func testConcernLinksUseTheDistinctChangesWhenEntityIDsCoincide() throws {
        let report = try analyzeMembers([("merged.js", .javascript, """
        function duplicated(){ oldHelper(); throw new Error("gone"); }
        function duplicated(){ newHelper(); return 105 * 114 + (122 << 59) / 143; }
        function oldHelper() { return 53; }
        """, """
        function duplicated(){ newHelper(); return 105 * 114 + (122 << 58) / 143; }
        function newHelper() { return 13; }
        """)])
        let members = HeuristicConcernGrouper.members(of: report, resolvedScopes: [:])
        let duplicates = members.indices.filter { members[$0].name == "duplicated" }
        XCTAssertEqual(duplicates.count, 2)
        XCTAssertEqual(Set(duplicates.map { members[$0].id }).count, 1)
        let links = HeuristicConcernGrouper.callLinks(in: report, members: members, behavioral: Array(members.indices))
        XCTAssertEqual(Set(links.filter { members[$0.callee].name == "newHelper" }.map(\.caller)), Set(duplicates))
    }

    func testVarCallableExportsAndWritesToPrivateOrNestedBindings() throws {
        let report = try analyzeMembers([
            ("whole.cjs", .javascript, "", "var run = function() {}; module.exports = run;"),
            ("named.cjs", .javascript, "", "var run = () => 1; exports.run = run;"),
            ("changed.cjs", .javascript, "", "var run = () => 1; run = () => 2; exports.run = run;"),
            ("late.cjs", .javascript, "", "module.exports = run; var run = () => 1;"),
            ("shadowClass.cjs", .javascript, "", """
            function run() {}
            const Holder = class run { reset() { run = null; } };
            module.exports = run;
            """),
            ("generator.cjs", .javascript, "", """
            function run() {}
            const iterator = function* run() { run = null; };
            exports.run = run;
            """),
            ("nested.cjs", .javascript, "", """
            (function () { function run() {} function unused() { var run = 0; } module.exports = run; })();
            """),
            ("captured.cjs", .javascript, "", """
            (function () { function run() {} function reset() { run = null; } reset(); module.exports = run; })();
            """),
            ("uses.cjs", .javascript, "", """
            const whole = require('./whole');
            const named = require('./named');
            const {run} = require('./named');
            const changed = require('./changed');
            const late = require('./late');
            const shadowClass = require('./shadowClass');
            const gen = require('./generator');
            const nested = require('./nested');
            const captured = require('./captured');
            function aWhole() { whole(); }
            function aNamed() { named.run(); }
            function aDestructured() { run(); }
            function aReassigned() { changed.run(); }
            function aLate() { late(); }
            function aClass() { shadowClass(); }
            function aGenerator() { gen.run(); }
            function anIIFE() { nested(); }
            function aCapturedWrite() { captured(); }
            """)
        ])
        let callers: Set = [
            "aWhole", "aNamed", "aDestructured", "aReassigned", "aClass", "aGenerator", "anIIFE", "aCapturedWrite",
            "aLate"
        ]
        XCTAssertEqual(callEdges(in: report, from: callers), [
            "aCapturedWrite -> ?captured - added", "aClass -> run direct added", "aDestructured -> run direct added",
            "aGenerator -> run direct added", "aLate -> ?late - added", "aNamed -> run direct added",
            "aReassigned -> ?run - added",
            "aWhole -> run direct added", "anIIFE -> run direct added"
        ])
    }

    func testAnnexBOnlyTreatsSimpleCatchNamesAsTransparent() throws {
        let report = try analyzeMembers([
            ("sloppy.cjs", .javascript, "", """
            function run() { return 'outer'; }
            try { throw 1; } catch (run) { { function run() { return 'inner'; } } }
            module.exports = { run };
            """),
            ("destructured.cjs", .javascript, "", """
            function run() { return 'outer'; }
            try { throw { run: 1 }; } catch ({run}) { { function run() { return 'inner'; } } }
            module.exports = { run };
            """),
            ("strict.cjs", .javascript, "", """
            "use strict";
            function run() { return 'outer'; }
            try { throw 1; } catch (run) { { function run() { return 'inner'; } } }
            module.exports = { run };
            """),
            ("uses.cjs", .javascript, "", """
            const sloppy = require('./sloppy');
            const destructured = require('./destructured');
            const strict = require('./strict');
            function useSloppy() { sloppy.run(); }
            function useDestructured() { destructured.run(); }
            function useStrict() { strict.run(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["useSloppy", "useDestructured", "useStrict"]), [
            "useDestructured -> run direct added", "useSloppy -> ?run - added", "useStrict -> run direct added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        for (name, path, line) in [("useDestructured()", "destructured.cjs", 0), ("useStrict()", "strict.cjs", 1)] {
            let edge = try XCTUnwrap(graph.edges.first { nodes[$0.caller]?.name == name })
            let target = try XCTUnwrap(nodes[edge.callee])
            XCTAssertEqual(target.path, path)
            XCTAssertEqual(target.range?.start.line, line)
        }
    }

    func testNestedPythonClassWinsOverSameNamedSubmoduleFactory() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", """
            class Outer:
                class Client:
                    def save(self): pass
            """),
            ("pkg/Outer.py", .python, "", """
            class FactoryClient:
                def save(self): pass
            def Client() -> FactoryClient: return FactoryClient()
            """),
            ("use.py", .python, "", """
            def nested():
                from pkg import Outer
                client = Outer.Client()
                client.save()
            """)
        ])
        XCTAssertTrue(callEdges(in: report, from: ["nested"]).contains("nested -> Outer.Client.save receiver added"))
    }

    func testStandaloneAndModuleCastsUseTheNearestTypeBindingAfterDecoding() throws {
        let report = try analyzeMembers([
            ("model.ts", .typescript, "", "export class Shape { fresh() {} }"),
            ("namespace.ts", .typescript, "", """
            import * as Model from './model';
            export function qualified<Model>(x: unknown) { const { fresh } = x as Model.Shape; }
            export function unqualified<Model>(x: unknown) { const { fresh } = x as Model; }
            """),
            ("scope.ts", .typescript, "", """
            function outer() {
                class Model { paint() {} }
                function shadow<Model>(x: unknown) { const { paint } = x as Model; }
                function nearer<Model>(x: unknown) {
                    {
                        class Model { sketch() {} }
                        const { sketch } = x as Model;
                        function nested<Model>(x: unknown) { const { sketch } = x as Model; }
                    }
                }
            }
            """)
        ])
        let qualified = try changedEntityID("qualified", in: report)
        let unqualified = try changedEntityID("unqualified", in: report)
        let shadow = try changedEntityID("shadow", in: report)
        let nearer = try changedEntityID("nearer", in: report)
        let nested = try changedEntityID("nested", in: report)
        let live = MemberReferences.references(in: report.files)
        XCTAssertTrue(live.contains { $0.user == qualified && $0.member == "fresh" })
        XCTAssertTrue(live.contains { $0.user == nearer && $0.member == "sketch" })
        XCTAssertFalse(live.contains { [unqualified, shadow, nested].contains($0.user) })
        XCTAssertEqual(try MemberReferences.references(in: decoded(report).files), live)
    }

    func testAugmentationUsesUnchangedExportMetadataByCanonicalPath() throws {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let sources = [
            ("augment.d.ts", """
            import './barrel';
            declare module './barrel' { interface Foo { extra(): void } }
            """),
            ("use.ts", "import type {Foo} from './barrel'; export function use(value: Foo) { value.extra(); }"),
            ("other/use.ts", """
            import type {Foo} from './source';
            export function other(value: Foo) { value.extra(); }
            """)
        ]
        let files = sources.map { path, text in
            FileComparison(
                old: nil,
                new: SourceSnapshot(path: path, revision: target, language: .typescript, text: text)
                    .with(
                        scriptModuleReexports: ["barrel.ts": [MemberModuleImport(
                            module: "./source",
                            names: ["Foo": "Pub"]
                        )]],
                        scriptModuleExplicitExports: ["source.ts": ["Pub"], "other/source.ts": ["Foo"]],
                        scriptModuleLocalExports: ["source.ts": ["Pub": "Impl"], "other/source.ts": ["Foo": "Impl"]]
                    )
            )
        }
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: files))
            .with(concerns: nil)
        XCTAssertEqual(callEdges(in: report, from: ["use", "other"]), [
            "other -> ?extra - added", "use -> Foo.extra receiver added"
        ])
        let use = try changedEntityID("use", in: report)
        let extra = try changedEntityID("extra", in: report)
        for version in try [report, decoded(report)] {
            XCTAssertTrue(FlowStackPlanner.plan(version).edges.flatMap(\.dependencies).contains(FlowStackDependency(
                prerequisite: extra, dependent: use, reason: .member
            )))
        }
    }

    private func charges(in report: RevisionFlowDeltaReport, from callers: Set<String>) -> [String] {
        callEdges(in: report, from: callers).filter { $0.contains("charge") }
    }

    private func decoded(_ report: RevisionFlowDeltaReport) throws -> RevisionFlowDeltaReport {
        try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
    }
}
