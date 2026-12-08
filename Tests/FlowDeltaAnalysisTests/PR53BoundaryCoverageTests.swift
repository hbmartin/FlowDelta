import FlowDeltaCore
import XCTest

final class PR53BoundaryCoverageTests: XCTestCase {
    func testPythonCleanupRoutesNormalAndAbruptExits() throws {
        let report = try analyzeMembers([
            ("run.py", .python, "", #"""
            class A:
                def hit(self): return "A"
            class B:
                def hit(self): return "B"

            def normal_else():
                x = A()
                replacement = B()
                try:
                    pass
                except ValueError:
                    return
                else:
                    x = replacement
                finally:
                    return x.hit()

            def parent_handler():
                x = A()
                replacement = B()
                try:
                    raise KeyError("missing")
                except ValueError:
                    pass
                except LookupError:
                    x = replacement
                finally:
                    x.hit()

            def break_in_handler():
                problem = A()
                for _ in [1]:
                    try:
                        raise KeyError("missing")
                    except LookupError as problem:
                        break
                return problem.hit()

            def continue_in_handler():
                problem = A()
                for _ in [1]:
                    try:
                        raise KeyError("missing")
                    except LookupError as problem:
                        continue
                return problem.hit()

            def handled_once():
                item = A()
                replacement = B()
                try:
                    raise TypeError()
                except Exception:
                    try:
                        raise
                    except TypeError:
                        return
                    finally:
                        item = replacement
                finally:
                    item.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["normal_else", "parent_handler", "break_in_handler", "continue_in_handler", "handled_once"],
                members: ["hit", "charge", "run", "save", "fn"]
            ),
            [
                "break_in_handler -> ?hit",
                "continue_in_handler -> ?hit",
                "handled_once -> B.hit @ run.py",
                "normal_else -> B.hit @ run.py",
                "parent_handler -> B.hit @ run.py"
            ]
        )
    }

    func testConditionalImportsResolveOnlyWhenTheOriginsAgree() throws {
        let report = try analyzeMembers([
            ("shared.py", .python, "", #"""
            class Item:
                def save(self): pass
            """#),
            ("fallback.py", .python, "", #"""
            class Item:
                def save(self): pass
            """#),
            ("p/__init__.py", .python, "", #"""
            from shared import Item
            from . import models as alternate
            """#),
            ("p/models.py", .python, "", #"""
            from shared import Item
            """#),
            ("q/__init__.py", .python, "", #"""
            from shared import Item
            """#),
            ("wild/__init__.py", .python, "", #"""
            from shared import Item
            from fallback import *
            """#),
            ("use.py", .python, "", #"""
            import p as selected
            if state:
                import q as selected
            import p as varying
            if state:
                import fallback as varying
            def shared_class():
                return selected.Item().save()
            def ambiguous_class():
                return varying.Item().save()
            def wildcard_class():
                import wild as source
                return source.Item().save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["shared_class", "ambiguous_class", "wildcard_class"],
                members: ["hit", "charge", "run", "save", "fn"]
            ),
            [
                "ambiguous_class -> ?save",
                "shared_class -> Item.save @ shared.py",
                "wildcard_class -> ?save"
            ]
        )
    }

    func testReplayDistinguishesLoopAndSwitchControl() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function doLoop() {
                let item = new Slow();
                function wrap() {
                    do { item = new Fast(); } while (false);
                }
                await wrap();
                return item.charge();
            }
            async function labeledLoop() {
                let item = new Slow();
                function change(){ return true; }
                function wrap() {
                    outer: for (const row of [[0]]) {
                        for (const [value] of [row]) {
                            if (change()) {
                                item = new Fast();
                                break outer;
                            }
                        }
                    }
                }
                await wrap();
                return item.charge();
            }
            async function selectSwitch(flag) {
                let item = new Slow();
                function wrap() {
                    switch(flag) {
                        case 1: item = new Fast(); break;
                        default: item = new Fast();
                    }
                }
                await wrap();
                return item.charge();
            }
            async function waiting(maybe) {
                let item = new Slow();
                function wrap() {
                    let flag = false;
                    let set = () => { throw 1; };
                    let uncertain = maybe;
                    try { uncertain ||= set(); } catch {}
                    try { flag ||= set(); } catch { item = new Fast(); }
                }
                await wrap();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["doLoop", "labeledLoop", "selectSwitch", "waiting"],
                members: ["hit", "charge", "run", "save", "fn"]
            ),
            [
                "doLoop -> Fast.charge @ use.js",
                "labeledLoop -> ?charge",
                "selectSwitch -> ?charge",
                "waiting -> ?charge"
            ]
        )
    }

    func testAwaitedLogicalValuesKeepDetachedWorkPossible() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function detachedOr() {
                let item = new Slow();
                async function update() { await 0; item = new Fast(); }
                async function wrap() { return (update() && 0) ?? undefined; }
                await wrap();
                await 0;
                return item.charge();
            }
            async function rejectedLeft() {
                let item = new Slow();
                async function reject() { throw 0; }
                function wrap() { return reject() || (item = new Slow()); }
                try { await wrap(); } catch { item = new Fast(); }
                return item.charge();
            }
            async function conditionalLeft(flag) {
                let item = new Slow();
                function yes() { return true; }
                function no() { return false; }
                function wrap() { return (flag ? yes() : no()) && (item = new Fast()); }
                await wrap();
                return item.charge();
            }
            async function uncertainLeft(check) {
                let item = new Slow();
                async function wrap() { return check() || (item = new Fast()); }
                await wrap();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["detachedOr", "rejectedLeft", "conditionalLeft", "uncertainLeft"],
                members: ["hit", "charge", "run", "save", "fn"]
            ),
            [
                "conditionalLeft -> ?charge",
                "detachedOr -> ?charge",
                "rejectedLeft -> ?charge",
                "uncertainLeft -> ?charge"
            ]
        )
    }

    func testConditionalWritesKeepTheExportSurfaceUncertain() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", #"""
            function actual() {}
            function alternate() {}
            module.exports = {run: actual};
            (function ({handler = (module.exports = {run: alternate})}) {} )({});
            """#),
            ("target.js", .javascript, "", #"""
            function actual() {}
            module.exports = {run: actual};
            for (let actual of []) { module.exports = {run: actual}; }
            """#),
            ("use.js", .javascript, "", #"""
            const fallback = require('./lib');
            const target = require('./target');
            function candidate() { fallback.run(); }
            function targetWrite() { target.run(); }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["candidate", "targetWrite"],
                members: ["run", "actual", "alternate"]
            ),
            [
                "candidate -> ?run",
                "targetWrite -> ?run"
            ]
        )
    }

    func testIterationTargetsRunComputedKeysAndPreservePossibleThrows() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }
            async function keyThrows() {
                let item = new Slow();
                function stop() { throw 1; }
                function wrap() {
                    try { for (const {[stop()]: value} of [{}]) { item = new Slow(); } }
                    catch { item = new Fast(); }
                }
                await wrap();
                return item.charge();
            }
            async function defaultThrows() {
                let item = new Slow();
                function stop() { throw 1; }
                function wrap() {
                    try { for (const {value = stop()} of [{}]) { item = new Slow(); } }
                    catch { item = new Fast(); }
                }
                await wrap();
                return item.charge();
            }
            async function memberTarget() {
                let item = new Slow();
                function wrap() {
                    let sink = {};
                    try {
                        for (sink.target of [1]) { item = new Fast(); break; }
                    } catch { item = new Slow(); }
                }
                await wrap();
                return item.charge();
            }
            async function objectRest() {
                let item = new Slow();
                function wrap() {
                    let sink = {};
                    try {
                        for ({x: sink.target, ...sink.rest} of [{x: 0}]) { item = new Fast(); break; }
                    } catch { item = new Slow(); }
                }
                await wrap();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["keyThrows", "defaultThrows", "memberTarget", "objectRest"],
                members: ["charge"]
            ),
            [
                "defaultThrows -> ?charge",
                "keyThrows -> Fast.charge @ use.js",
                "memberTarget -> ?charge",
                "objectRest -> ?charge"
            ]
        )
    }

    func testFactoryParameterDoesNotResolveItsOwnDefaultToATopLevelDeclaration() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function actual() {}
            module.exports = {run: actual};
            (function (actual = (module.exports = {run: actual})) {})();
            """),
            ("use.js", .javascript, "", """
            const lib = require('./lib');
            function run() { lib.run(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["run", "actual"]),
            ["run -> ?run"]
        )
    }

    func testExactMethodInALexicallyLocalClass() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            def run():
                class Parent:
                    def hit(self): return "local"
                class Child(Parent):
                    def hit(self): return super().hit()
                return Child().hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> Child.hit @ use.py"]
        )
    }

    func testUnconstrainedGoReceiverStaysUnresolved() throws {
        let report = try analyzeMembers([
            ("mod.go", .go, "", #"""
            package example
            type Ledger struct { Value int }
            func (entry Ledger) ApplyChange(v int) int { return v + entry.Value }
            type Wrapped[T any] struct { current T }
            func (entry Wrapped[T]) Set(v T) T { return v }
            func RunUnknown(entry any) { entry.ApplyChange(1) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["RunUnknown"],
                members: ["ApplyChange"]
            ),
            [
                "RunUnknown -> ?ApplyChange"
            ]
        )
    }

    func testIncompleteImportDoesNotPublishAmbientTypes() throws {
        let report = try analyzeMembers([
            ("ambient.d.ts", .typescript, "", #"""
            interface Widget { hit(): void }
            import type { Widget as Missing } from
            """#),
            ("regular.ts", .typescript, "", #"""
            export function run(value: Widget) { value.hit(); }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "charge", "run", "save", "fn"]
            ),
            [
                "run -> ?hit"
            ]
        )
    }

    func testEscapedModuleSpecifierUsesItsDecodedPath() throws {
        let report = try analyzeMembers([
            ("shared.js", .javascript, "", #"""
            export function run() {}
            """#),
            ("use.ts", .typescript, "", #"""
            import {run as action} from "./sh\u0061red.js";
                export function call() { action(); }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["call"],
                members: ["run", "action"]
            ),
            [
                "call -> run @ shared.js"
            ]
        )
    }
}
