@testable import FlowDeltaCore
import XCTest

final class ComprehensiveResolutionTests: XCTestCase {
    func testRequireSelectsOneSurfaceAndRespectsKnownPropertyOrder() throws {
        let report = try analyzeMembers([
            ("conditional.js", .javascript, "", """
            function run() {}
            function impl() {}
            if (enabled) module.exports = { run: impl };
            """),
            ("opaque.js", .javascript, "", "function run() {} module.exports = createAPI();"),
            ("later.js", .javascript, "", "function wrapped() {} module.exports = { ...base, ['run']: wrapped };"),
            ("earlier.js", .javascript, "", "function run() {} module.exports = { run, ...base };"),
            ("ordered.js", .javascript, "", "function impl() {} module.exports = { run: impl };"),
            ("ordered.ts", .typescript, "", "export function run() {}"),
            ("ordered/index.js", .javascript, "", "function deep() {} module.exports = { run: deep };"),
            ("use.js", .javascript, "", """
            const conditional = require('./conditional');
            const opaque = require('./opaque');
            const later = require('./later');
            const earlier = require('./earlier');
            const ordered = require('./ordered');
            const explicit = require('./ordered/index.js');
            export function a() { conditional.run(); }
            export function b() { opaque.run(); }
            export function c() { later.run(); }
            export function d() { earlier.run(); }
            export function e() { ordered.run(); }
            export function f() { explicit.run(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["a", "b", "c", "d", "e", "f"]), [
            "a -> ?run - added", "b -> ?run - added", "c -> wrapped direct added",
            "d -> ?run - added", "e -> impl direct added", "f -> deep direct added"
        ])
    }

    func testNestedPythonResultsAndPackageOwnership() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            class Client:
                def save(self): pass
            """),
            ("pkg/holder.py", .python, "", """
            class Outer:
                class Client:
                    def save(self): pass
            """),
            ("pkg/holder/__init__.py", .python, "", "class Different: pass"),
            ("pkg/__init__.py", .python, "", "from .factory import make"),
            ("pkg/factory.py", .python, "", """
            class Product:
                def save(self): pass
            def make() -> Product: return Product()
            """),
            ("use.py", .python, "", """
            from lib import Client
            from pkg import make
            from pkg.holder import Outer
            class Client(Client): pass
            def inherited(): return Client().save()
            def package(): return Outer.Client().save()
            def factory(): return make().save()
            class LocalResult:
                def save(self): pass
            def local():
                def create() -> LocalResult: return LocalResult()
                return create().save()
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let outcomes = graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller]?.name, let callee = nodes[edge.callee],
                  callee.name.contains("save") else { return nil }
            return "\(caller) -> \(callee.path ?? "?")"
        }
        XCTAssertEqual(outcomes.sorted(), [
            "factory() -> pkg/factory.py", "inherited() -> lib.py", "local() -> use.py", "package() -> ?"
        ])
    }

    func testTypeScriptAliasesAndExternalAugmentationsRespectTheirOrigin() throws {
        let report = try analyzeMembers([
            ("packages/a/src/utils.ts", .typescript, "", "export class Local { hit() {} }"),
            ("packages/b/src/other.ts", .typescript, "", "export class Other { hit() {} }"),
            ("packages/a/src/nested/use.ts", .typescript, "", """
            import type { Local } from '@/utils';
            import type { Other } from '@/other';
            import type { Request } from "external";
            export function local(value: Local) { value.hit(); }
            export function foreign(value: Other) { value.hit(); }
            export function augmented(value: Request) { value.example(); }
            """),
            ("external.d.ts", .typescript, "", """
            import "external";
            declare module "external" { interface Request { example(): void } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["local", "foreign", "augmented"]), [
            "augmented -> Request.example receiver added",
            "foreign -> ?hit - added",
            "local -> Local.hit receiver added"
        ])
    }

    func testMergedTypeScriptAugmentationResolvesItsSiblingType() throws {
        let report = try analyzeMembers([
            ("source.ts", .typescript, "", "export class Container {} export class Shared {}"),
            ("other.ts", .typescript, "", "export interface Shared { other(): void }"),
            ("augment.d.ts", .typescript, "", """
            import './source';
            declare module './source' {
                interface Container { result: Shared }
                interface Shared { extra(): void }
            }
            """),
            ("use.ts", .typescript, "", """
            import type { Container } from "./source";
            export function use(container: Container) { container.result.extra(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["use"]), ["use -> Shared.extra receiver added"])
    }

    func testSwiftProtocolContractAndUnconfiguredAlternatives() throws {
        let report = try analyzeMembers([("use.swift", .swift, "", """
        protocol Saving { func save() }
        extension Saving { func save() {} }
        func forward(_ value: any Saving) { value.save() }
        #if DEBUG
        func helper() {}
        #else
        func helper() {}
        #endif
        func unresolved() { helper() }
        """)])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let targets = graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller]?.name, let target = nodes[edge.callee] else { return nil }
            if caller.hasPrefix("forward("), target.name.contains("save") {
                return "forward -> \(target.range?.start.line ?? -1)"
            }
            if caller.hasPrefix("unresolved("), target.name.contains("helper") {
                return "unresolved -> \(target.external)"
            }
            return nil
        }
        XCTAssertEqual(targets.sorted(), ["forward -> 0", "unresolved -> true"])
    }

    func testAsyncFinalizerResumesEnclosingFinallyAndLoopTransfers() throws {
        let report = try analyzeMembers([("effects.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        async function nested() {
            let item = new Slow(), gate = true;
            async function original() { await 0; gate = false; }
            async function wrap() {
                try {
                    try { return original(); }
                    finally { await 0; }
                } finally { gate ||= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        async function escapingLoop() {
            let item = new Slow();
            async function original() { await 0; }
            async function wrap() {
                for (;;) {
                    try { return original(); }
                    finally { const result = await 0; break; }
                }
                item = new Fast();
            }
            await wrap();
            return item.charge();
        }
        async function late(unknown) {
            let item = new Slow();
            function wrap() {
                unknown(() => { later; item = new Fast(); });
                const later = 0;
            }
            await wrap();
            return item.charge();
        }
        """)])
        XCTAssertEqual(
            callEdges(in: report, from: ["escapingLoop", "late", "nested"]).filter { $0.contains("charge") },
            [
                "escapingLoop -> Fast.charge receiver added",
                "late -> ?charge - added",
                "nested -> Fast.charge receiver added"
            ]
        )
    }

    func testScriptEffectsSurviveEvaluationAndAsyncBoundaries() throws {
        let report = try analyzeMembers([("effects.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function computed() {
            let item = new Slow();
            const {[(item = new Fast(), "key")]: value} = {key: 0};
            return item.charge();
        }
        async function adopted() {
            let item = new Slow();
            async function change() { await 0; item = new Fast(); }
            await Promise.all([change()]);
            return item.charge();
        }
        async function discarded() {
            let item = new Slow();
            async function change() { await 0; item = new Fast(); }
            await (change(), 0);
            return item.charge();
        }
        async function setter(input) {
            let item = new Slow(), gate = false;
            function change() {
                try { input.value = (gate = true); }
                catch { gate &&= (item = new Fast()); }
            }
            await change();
            return item.charge();
        }
        function escaped() {
            let item = new Slow();
            function identity(callback) { return callback; }
            const later = identity(() => { item = new Fast(); });
            later();
            return item.charge();
        }
        """)])
        let edges = callEdges(in: report, from: ["computed", "adopted", "discarded", "setter", "escaped"])
        XCTAssertEqual(edges.filter { $0.contains("charge") }, [
            "adopted -> Fast.charge receiver added", "computed -> Fast.charge receiver added",
            "discarded -> ?charge - added", "escaped -> ?charge - added", "setter -> ?charge - added"
        ])
    }
}
