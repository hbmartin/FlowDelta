@testable import FlowDeltaCore
import Foundation
import XCTest

final class PR45ResolutionTests: XCTestCase {
    func testInvocationUsesCurrentCapturesAndStopsEachExecutorAtSuspension() throws {
        let report = try analyzeMembers([("calls.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function beforeAwait() {
            let item = new Slow();
            new Promise(async () => { change(); await 0; });
            item.charge();
            function change() { item = new Fast(); }
        }
        function afterAwait() {
            let item = new Slow();
            new Promise(async () => { await 0; change(); });
            item.charge();
            function change() { item = new Fast(); }
        }
        function awaitOperand() {
            let item = new Slow();
            new Promise(async () => { await change(); });
            item.charge();
            function change() { item = new Fast(); }
        }
        function nestedSuspension() {
            let item = new Slow();
            new Promise(() => { change(); });
            item.charge();
            async function change() { await 0; item = new Fast(); }
        }
        function gateOpens() {
            let gate = true, item = new Slow();
            let cb = () => {};
            const later = () => { item = new Fast(); };
            const update = () => { gate ||= (cb = later); };
            gate = false;
            update();
            cb();
            item.charge();
        }
        function gateCloses() {
            let gate = false, item = new Slow();
            let cb = () => {};
            const later = () => { item = new Fast(); };
            const update = () => { gate ||= (cb = later); };
            gate = true;
            update();
            cb();
            item.charge();
        }
        function loopGate(flag) {
            let gate = true, item = new Slow();
            let cb = () => {};
            const later = () => { item = new Fast(); };
            const update = () => { gate ||= (cb = later); };
            while (flag) { gate = false; update(); cb(); item.charge(); }
        }
        """)])
        let callers: Set = [
            "beforeAwait", "afterAwait", "awaitOperand", "nestedSuspension", "gateOpens", "gateCloses", "loopGate"
        ]
        XCTAssertEqual(callEdges(in: report, from: callers).filter { $0.contains("charge") }, [
            "afterAwait -> Slow.charge receiver added",
            "awaitOperand -> Fast.charge receiver added",
            "beforeAwait -> Fast.charge receiver added",
            "gateCloses -> Slow.charge receiver added",
            "gateOpens -> ?charge - added",
            "loopGate -> ?charge - added",
            "nestedSuspension -> Slow.charge receiver added"
        ])
    }

    func testLongInvocationChainsWidenTransitiveWrites() throws {
        let chain = (0 ..< 19).map { "function step\($0)() { step\($0 + 1)(); }" }.joined(separator: "\n")
        let report = try analyzeMembers([("chain.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function deep() {
            let item = new Slow();
            new Promise(() => { step0(); });
            item.charge();
            \(chain)
            function step19() { item = new Fast(); }
        }
        """)])
        XCTAssertTrue(callEdges(in: report, from: ["deep"]).contains("deep -> ?charge - added"))
    }

    func testSkippedLogicalBranchKeepsTheNestedCallableAnalysis() throws {
        let report = try analyzeMembers([("calls.js", .javascript, "", """
        function outer() {
            class Pane { draw() {} }
            let flag = true;
            function install() {
                flag ||= function wrapper() {
                    function inner() { let item = new Pane(); item.draw(); }
                    inner();
                };
            }
            flag = false;
            install();
            flag();
        }
        """)])
        XCTAssertTrue(callEdges(in: report, from: ["inner"]).contains("inner -> Pane.draw receiver added"))
    }

    func testDeepFinalizerTransfersAndNamedSubmoduleFactories() throws {
        let depth = 25
        let finalizers = (1 ... depth).map { level in
            let indent = String(repeating: "    ", count: level)
            return "\(indent)try:\n\(indent)    pass\n\(indent)finally:\n"
        }.joined()
        let change = String(repeating: "    ", count: depth + 1) + "item = Fast()"
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", ""),
            ("pkg/sub.py", .python, "", """
            class Client:
                def save(self): pass
            def make() -> Client: return Client()
            """),
            ("use.py", .python, "", """
            class Slow:
                def charge(self): pass
            class Fast:
                def charge(self): pass
            def nested():
                item = Slow()
            \(finalizers)\(change)
                item.charge()
            def continued():
                item = Slow()
                while True:
                    try:
                        break
                    finally:
                        try: pass
                        finally: item = Fast()
                item.charge()
            def from_factory():
                from pkg import sub
                client = sub.make()
                client.save()
            def direct_factory():
                import pkg.sub as sub
                client = sub.make()
                client.save()
            """)
        ])
        let callers: Set = ["nested", "continued", "from_factory", "direct_factory"]
        let edges = callEdges(in: report, from: callers).filter { $0.contains("charge") || $0.contains("save") }
        XCTAssertEqual(edges, [
            "continued -> Fast.charge receiver added", "direct_factory -> Client.save receiver added",
            "from_factory -> Client.save receiver added", "nested -> Fast.charge receiver added"
        ])
    }

    func testMergedAmbientModulesAndAugmentationsKeepOriginalTypeIdentity() throws {
        let report = try analyzeMembers([
            ("source.ts", .typescript, "", "export class Foo { render() {} }"),
            ("other/source.ts", .typescript, "", "export class Foo { render() {} }"),
            ("augment.d.ts", .typescript, "", """
            import './source';
            declare module './source' { interface Foo { extra(): void } }
            declare module './other/source' { interface Foo { other(): void } }
            """),
            ("ambient/a.d.ts", .typescript, "", """
            declare module 'shared' { export interface Client { left(): void } }
            """),
            ("ambient/b.d.ts", .typescript, "", """
            declare module 'shared' { export interface Client { right(): void } }
            declare module 'different' { export interface Client { right(): void } }
            """),
            ("use.ts", .typescript, "", """
            import type { Foo } from './source';
            import type { Client } from 'shared';
            export function augmented(value: Foo) { value.render(); value.extra(); value.other(); }
            export function merged(value: Client) { value.left(); value.right(); }
            """)
        ])
        let targets = try callees(in: report, from: ["augmented", "merged"])
        XCTAssertEqual(targets["augmented.Foo.render"]?.path, "source.ts")
        XCTAssertEqual(targets["augmented.Foo.extra"]?.path, "augment.d.ts")
        XCTAssertEqual(targets["augmented.other"]?.external, true)
        XCTAssertEqual(targets["merged.Client.left"]?.path, "ambient/a.d.ts")
        XCTAssertEqual(targets["merged.Client.right"]?.path, "ambient/b.d.ts")
        XCTAssertEqual(targets["merged.Client.right"]?.range?.start.line, 0)
        let reads = MemberReferences.references(in: report.files)
        let augmented = try changedEntityID("augmented", in: report)
        XCTAssertEqual(Set(reads.filter { $0.user == augmented }.map(\.member)), ["extra", "render"])
    }

    func testGenericCastUsesLexicalTypeParametersBeforeImports() throws {
        let report = try analyzeMembers([
            ("model.ts", .typescript, "", "export class Model { paint() {} }"),
            ("use.ts", .typescript, "", """
            import type { Model } from './model';
            export function shadow<Model extends { paint(): void }>(value: Model) {
                const { paint } = value as Model;
            }
            export function imported(value: unknown) { const { paint } = value as Model; }
            export class Container<Model> {
                read(value: Model) { const { paint } = value as Model; }
            }
            """)
        ])
        let references = MemberReferences.references(in: report.files)
        let imported = try changedEntityID("imported", in: report)
        XCTAssertEqual(Set(references.filter { $0.member == "paint" }.map(\.user)), [imported])
    }

    func testCommonJSUsesCorrectTopLevelFunctionAcrossScopesAndWrites() throws {
        let report = try analyzeMembers([
            ("async.cjs", .javascript, "", """
            function run() { return 'outer'; }
            { async function run() { return 'inner'; } }
            module.exports = { run };
            """),
            ("shielded.cjs", .javascript, "", """
            function run() { return 'outer'; }
            { let run; { function run() { return 'inner'; } } }
            module.exports = { run };
            """),
            ("sloppy.cjs", .javascript, "", """
            function run() { return 'outer'; }
            { { function run() { return 'inner'; } } }
            module.exports = { run };
            """),
            ("strict.cjs", .javascript, "", """
            #!/usr/bin/env node
            "use strict";
            (() => { function f() { return 1; } { function f() { return 2; } } module.exports = f; })();
            """),
            ("writes.cjs", .javascript, "", """
            function original() {}
            function replacement() {}
            const api = { stable: original };
            original = replacement;
            module.exports = api;
            module.exports.stale = original;
            module.exports.untouched = replacement;
            """),
            ("reassigned.cjs", .javascript, "", """
            function original() {}
            function replacement() {}
            original = replacement;
            const api = { stale: original };
            module.exports = api;
            """),
            ("use.cjs", .javascript, "", """
            const asynchronous = require('./async.cjs');
            const shielded = require('./shielded.cjs');
            const sloppy = require('./sloppy.cjs');
            const strict = require('./strict.cjs');
            const writes = require('./writes.cjs');
            const reassigned = require('./reassigned.cjs');
            function usesAsync() { asynchronous.run(); }
            function usesShielded() { shielded.run(); }
            function usesSloppy() { sloppy.run(); }
            function usesStrict() { strict(); }
            function usesWrites() { writes.stable(); writes.stale(); writes.untouched(); }
            function usesReassigned() { reassigned.stale(); }
            """)
        ])
        let names: Set = ["usesAsync", "usesShielded", "usesSloppy", "usesStrict", "usesWrites", "usesReassigned"]
        let targets = try callees(in: report, from: names)
        for caller in ["usesAsync", "usesShielded"] {
            XCTAssertEqual(targets[caller + ".run"]?.range?.start.line, 0)
        }
        XCTAssertEqual(targets["usesSloppy.run"]?.external, true)
        XCTAssertEqual(targets["usesStrict.f"]?.range?.start.line, 2)
        XCTAssertEqual(targets["usesWrites.stale"]?.external, true)
        XCTAssertEqual(targets["usesReassigned.stale"]?.external, true)
        XCTAssertEqual(targets["usesWrites.original"]?.range?.start.line, 0)
        XCTAssertEqual(targets["usesWrites.replacement"]?.range?.start.line, 1)
    }

    func testCollisionIdentitySurvivesJSONAndDrivesStackAndConcernLinks() throws {
        let report = try analyzeMembers([
            ("helper.cjs", .javascript, "", "function helper() {} module.exports = helper;"),
            ("use.cjs", .javascript, "", """
            "use strict";
            const helper = require('./helper.cjs');
            if (first) { function duplicated() {} }
            if (second) { function duplicated() { helper(); } }
            """)
        ])
        let helper = try changedEntityID("helper", in: report)
        let graph = try XCTUnwrap(report.callGraph)
        let changes = try [2, 3].map { line in
            try XCTUnwrap(report.entityChanges.first {
                $0.new?.name == "duplicated" && $0.new?.range.start.line == line
            })
        }
        let callers = try [2, 3].map { line in
            try XCTUnwrap(graph.nodes.first { $0.name == "duplicated()" && $0.range?.start.line == line })
        }
        XCTAssertNotEqual(callers[0].id, callers[1].id)
        let duplicate = try XCTUnwrap(changes[1].entityID)
        let replayed = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
        for version in [report, replayed] {
            let identities = CallNodeIdentity(version)
            for (change, caller) in zip(changes, callers) {
                XCTAssertEqual(identities.node(for: change), caller.id)
                XCTAssertEqual(identities.change(for: caller.id), change)
            }
            XCTAssertTrue(FlowStackPlanner.dependencies(in: version, index: StackEntityIndex(report: version))
                .contains(FlowStackDependency(prerequisite: helper, dependent: duplicate, reason: .call)))
            XCTAssertTrue((version.concerns ?? []).flatMap(\.links).contains {
                $0.from == duplicate && $0.to == helper && $0.reason == .call
            })
        }
    }

    private func callees(
        in report: RevisionFlowDeltaReport, from callers: Set<String>
    ) throws -> [String: CallGraphNode] {
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var result: [String: CallGraphNode] = [:]
        for edge in graph.edges {
            let caller = try XCTUnwrap(byID[edge.caller]).name.prefix { $0 != "(" }
            let callee = try XCTUnwrap(byID[edge.callee])
            if callers.contains(String(caller)) {
                let key = "\(caller).\(callee.name.prefix { $0 != "(" })"
                XCTAssertNil(result.updateValue(callee, forKey: key), key)
            }
        }
        return result
    }
}
