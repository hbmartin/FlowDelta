@testable import FlowDeltaCore
import XCTest

final class PR44ResolutionTests: XCTestCase {
    func testPromiseEffectsEndAtSuspensionAndIgnoreGeneratorBodies() throws {
        let report = try analyzeMembers([("executors.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        function fail() { throw Error(); }
        function suspended() {
            let item = new Slow(), scratch;
            new Promise(async () => { scratch = await 0; item = new Fast(); });
            item.charge();
        }
        function beforeSuspension() {
            let item = new Slow(), scratch;
            new Promise(async () => { item = new Fast(); scratch = await 0; });
            item.charge();
        }
        function interrupted() {
            let item = new Slow(), scratch;
            new Promise(() => { scratch = fail(); item = new Fast(); });
            item.charge();
        }
        function generator() {
            let item = new Slow();
            new Promise(function* () { item = new Fast(); });
            item.charge();
        }
        function synchronous() {
            let item = new Slow();
            new Promise(resolve => { item = new Fast(); resolve(0); });
            item.charge();
        }
        """)])
        XCTAssertEqual(try targets(report, member: "charge"), [
            "beforeSuspension": "Fast.charge",
            "generator": "Slow.charge",
            "interrupted": "?charge",
            "suspended": "Slow.charge",
            "synchronous": "Fast.charge"
        ])
    }

    func testLogicalAssignmentsEvaluateOnlyFeasibleEffects() throws {
        let cases = [
            ("or", "||=", "true", "false"),
            ("and", "&&=", "false", "true"),
            ("nullish", "??=", "false", "null")
        ]
        let functions = cases.flatMap { name, op, skip, take in
            [("skip", skip), ("take", take), ("maybe", "condition"), ("loop", skip)].map { mode, initial in
                let effect = "flag \(op) new Promise(resolve => { item = new Fast(); resolve(0); });"
                let body = mode == "loop" ? "while (condition) { \(effect) item.charge(); flag = \(initial); }"
                    : "\(effect) item.charge();"
                return """
                function \(mode)_\(name)(condition) {
                    let item = new Slow(), flag = \(initial);
                    \(body)
                }
                """
            }
        }.joined(separator: "\n")
        let report = try analyzeMembers([("logical.js", .javascript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        \(functions)
        """)])
        var expected: [String: String] = [:]
        for (name, _, _, _) in cases {
            expected["skip_\(name)"] = "Slow.charge"
            expected["take_\(name)"] = "Fast.charge"
            expected["maybe_\(name)"] = "?charge"
            expected["loop_\(name)"] = "Slow.charge"
        }
        XCTAssertEqual(try targets(report, member: "charge"), expected)
    }

    func testPythonGuardHandlerAndFinalizerTransfer() throws {
        let report = try analyzeMembers([("control.py", .python, "", """
        class Slow:
            def charge(self): pass
        class Fast:
            def charge(self): pass
        def guard_write(flag):
            item = Slow()
            match flag:
                case _ if (item := Fast()) and flag: pass
                case _: item.charge()
        def pattern_may_miss(subject, flag):
            item = Slow()
            match subject:
                case 1 if (item := Fast()) and flag: pass
                case _: item.charge()
        def exception_alias():
            try:
                raise ValueError()
            except ValueError as item:
                item = Slow()
            item.charge()
        def cleared_in_finally():
            try:
                raise ValueError()
            except ValueError as item:
                item = Slow()
            finally:
                item.charge()
        def untouched():
            item = Slow()
            try:
                item = Fast()
            finally:
                if False:
                    item = Slow()
            item.charge()
        def overwritten(factory):
            item = Slow()
            try:
                item = Fast()
            finally:
                item = factory()
            item.charge()
        def finalizes_break():
            item = Slow()
            while True:
                try:
                    item = Fast()
                    break
                finally:
                    if False:
                        item = Slow()
            item.charge()
        """)])
        XCTAssertEqual(try targets(report, member: "charge"), [
            "cleared_in_finally": "?charge",
            "exception_alias": "?charge",
            "finalizes_break": "Fast.charge",
            "guard_write": "Fast.charge",
            "overwritten": "?charge",
            "pattern_may_miss": "?charge",
            "untouched": "Fast.charge"
        ])
    }

    func testPythonAnnotationsCapturesAndLocalImports() throws {
        let report = try analyzeMembers([
            ("types.py", .python, "", """
            class Base:
                def save(self): pass
            class Concrete(Base):
                def save(self): pass
            class Client:
                def save(self): pass
            def outer(Client):
                def middle():
                    global Client
                    def global_read():
                        Client().save()
                def captured():
                    Client().save()
            class Annotated:
                client: Base
                def __init__(self): self.client = Concrete()
                def plain(self): self.client.save()
            class Default:
                client: Base = Base()
                def __init__(self): self.client = Concrete()
                def default_value(self): self.client.save()
            class Unknown:
                client: Base
                def __init__(self, client): self.client = client
                def annotation(self): self.client.save()
            class Conflict:
                client: Base
                def __init__(self): self.client = Concrete()
                def reset(self): self.client = Base()
                def conflict(self): self.client.save()
            """),
            ("pkg/models.py", .python, "", """
            class Outer:
                class Inner:
                    @staticmethod
                    def create(): pass
            """),
            ("local.py", .python, "", """
            def nested():
                from pkg.models import Outer
                Outer.Inner.create()
            def submodule():
                from pkg import models
                models.Outer.Inner.create()
            """)
        ])
        XCTAssertEqual(try targets(report, member: "save"), [
            "Annotated.plain": "Concrete.save",
            "Conflict.conflict": "?save",
            "Default.default_value": "Concrete.save",
            "Unknown.annotation": "Base.save",
            "captured": "?save",
            "global_read": "Client.save"
        ])
        XCTAssertEqual(try targets(report, member: "create"), [
            "nested": "Outer.Inner.create",
            "submodule": "Outer.Inner.create"
        ])
    }

    func testScriptTypeImportsKeepModuleIdentityAndUseTheTypeSpaceForCasts() throws {
        let result = try analyzeMembers([
            ("src/Card.ts", .typescript, "", "export class Card { render() {} }"),
            ("src/model.ts", .typescript, "", "export class Model { paint() {} static zero() {} }"),
            ("external.d.ts", .typescript, "", """
            declare module 'one' { export interface Shape { p(): void; left: number } }
            declare module 'two' { export interface Shape { p(): void; right: number } }
            interface Shape { p(): void; unrelated: number }
            """),
            ("src/uses.ts", .typescript, "", """
            import type { Shape } from 'two';
            import type { Shape as Missing } from 'undeclared';
            import type { Model } from './model';
            import { Model as RuntimeModel } from './model';
            import { Card } from '@/Card';
            import { Card as Home } from '~/Card';
            import { Card as Bare } from 'Card';
            export function ambient(p: Shape) { p.p(); return p.right; }
            export function unrelated(p: Missing) { p.p(); }
            export function alias(p: Card) { p.render(); }
            export function home(p: Home) { p.render(); }
            export function bare(p: Bare) { p.render(); }
            export function cast(value: unknown) { const { paint } = value as Model; }
            export function typeQuery(value: unknown) { const { zero } = value as typeof RuntimeModel; }
            """)
        ])
        let graph = try XCTUnwrap(result.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let ambient = try XCTUnwrap(graph.edges.first { nodes[$0.caller]?.name.hasPrefix("ambient(") == true })
        let definer = try XCTUnwrap(nodes[ambient.callee])
        XCTAssertEqual(definer.range?.start.line, 1)
        XCTAssertEqual(ambient.resolution, .receiver)
        XCTAssertEqual(try targets(result, member: "render"), [
            "alias": "Card.render", "bare": "?render", "home": "Card.render"
        ])
        let references = MemberReferences.references(in: result.files)
        for (caller, member) in [("cast", "paint"), ("typeQuery", "zero"), ("ambient", "right")] {
            let id = try changedEntityID(caller, in: result)
            XCTAssertTrue(references.contains { $0.user == id && $0.member == member }, caller)
        }
        XCTAssertEqual(try targets(result, member: "p")["unrelated"], "?p")
    }

    func testCommonJSStableBindingsAndPropertyDescriptors() throws {
        let result = try analyzeMembers([
            ("stable.cjs", .javascript, "", """
            function helper() {}
            function latest() {}
            const api = { helper };
            module.exports = api;
            module.exports.overwritten = latest;
            """),
            ("mutation.cjs", .javascript, "", """
            function original() {}
            function replacement() {}
            const api = { fn: original };
            module.exports = api;
            api.fn = replacement;
            """),
            ("accessor.cjs", .javascript, "", """
            function early() {}
            function late() {}
            module.exports = { get x() { return early; }, y: early };
            exports = module.exports;
            exports.x = late;
            module.exports.y = late;
            """),
            ("annex.cjs", .javascript, "", """
            (() => { function f() { return 1; } { function f() { return 2; } } module.exports = f; })();
            """),
            ("strict.cjs", .javascript, "", """
            "use strict";
            (() => {
                function f() { return 1; }
                { function f() { return 2; } }
                module.exports = f;
            })();
            """),
            ("caller.cjs", .javascript, "", """
            const stable = require('./stable.cjs');
            const { helper: selected } = require('./stable.cjs');
            const mutation = require('./mutation.cjs');
            const accessor = require('./accessor.cjs');
            const sloppy = require('./annex.cjs');
            const strict = require('./strict.cjs');
            function source() { stable.helper(); }
            function destructured() { selected(); }
            function uncertain() { mutation.fn(); }
            function getter() { accessor.x(); }
            function writable() { accessor.y(); }
            function overwritten() { stable.overwritten(); }
            function annex() { sloppy(); }
            function directive() { strict(); }
            """)
        ])
        let graph = try XCTUnwrap(result.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let expected = [
            "source": "helper", "destructured": "helper", "uncertain": "?fn", "getter": "?x",
            "writable": "late", "overwritten": "latest", "annex": "?sloppy", "directive": "f"
        ]
        for (caller, target) in expected {
            let edge = try XCTUnwrap(graph.edges.first { byID[$0.caller]?.name.hasPrefix(caller + "(") == true })
            let node = try XCTUnwrap(byID[edge.callee])
            let name = node.name.components(separatedBy: "(")[0]
            XCTAssertEqual(node.external ? "?" + name : name, target, caller)
            if caller == "directive" {
                XCTAssertEqual(node.range?.start.line, 2)
            }
        }
    }

    private func targets(_ report: RevisionFlowDeltaReport, member: String) throws -> [String: String] {
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var result: [String: String] = [:]
        for edge in graph.edges {
            let source = try XCTUnwrap(nodes[edge.caller]).name.components(separatedBy: "(")[0]
            let node = try XCTUnwrap(nodes[edge.callee])
            let name = node.name.components(separatedBy: "(")[0]
            guard name.components(separatedBy: ".").last == member else { continue }
            XCTAssertNil(result[source], source)
            XCTAssertEqual(edge.resolution, node.external ? nil : .receiver, source)
            result[source] = node.external ? "?" + name : name
        }
        return result
    }
}
