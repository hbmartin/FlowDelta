@testable import FlowDeltaCore
import XCTest

final class PR43ResolutionTests: XCTestCase {
    func testPythonMatchCasesKeepIndependentLoopExitsAndCaptureBindings() throws {
        let report = try analyzeMembers([("case.py", .python, "", """
        class Slow:
            def charge(self): pass
        class Fast:
            def charge(self): pass
        class Cart:
            def checkout(self): pass
        def run(cmd):
            item = Fast()
            while True:
                match cmd:
                    case 'q':
                        return
                    case 's':
                        item = Slow()
                        break
            item.charge()
        def capture(value, cart: Cart):
            match value:
                case {"cart": cart}:
                    cart.checkout()
        def exhaustive(value):
            item = Fast()
            match value:
                case _ as captured:
                    item = Slow()
            item.charge()
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["run", "capture", "exhaustive"]).filter {
            $0.contains("charge") || $0.contains("checkout")
        }, [
            "capture -> ?checkout - added",
            "exhaustive -> Slow.charge receiver added",
            "run -> Slow.charge receiver added"
        ])
    }

    func testPythonProtectedSuitesAndWeakAssignmentsKeepTheRightEvidence() throws {
        let report = try analyzeMembers([("suite.py", .python, "", """
        class Slow:
            def charge(self): pass
        class Fast:
            def charge(self): pass
        class Cart:
            def checkout(self): pass
        def fetch(): pass
        def attempt():
            item = Slow()
            try:
                item.charge()
                item = Fast()
            except RuntimeError:
                pass
        def enter():
            item = Slow()
            with fetch():
                item.charge()
                item = Fast()
        def fresh():
            cart = fetch()
            cart.checkout()
        def pair():
            cart, other = fetch()
            cart.checkout()
        def target():
            with fetch() as cart:
                cart.checkout()
        def replaced(cart: Slow):
            cart = fetch()
            cart.checkout()
        """)])
        let readers: Set = ["attempt", "enter", "fresh", "pair", "target", "replaced"]
        XCTAssertEqual(callEdges(in: report, from: readers).filter {
            $0.contains("charge") || $0.contains("checkout")
        }, [
            "attempt -> Slow.charge receiver added",
            "enter -> Slow.charge receiver added",
            "fresh -> Cart.checkout receiver added",
            "pair -> Cart.checkout receiver added",
            "replaced -> ?checkout - added",
            "target -> Cart.checkout receiver added"
        ])
    }

    func testPythonAnnotationNestedClassAndLexicalImportsResolveToTheirOwnTypes() throws {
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
            class Store:
                def save(self): pass
            class Holder:
                store: Store
                def __init__(self, store):
                    self.store = store
                def use(self):
                    self.store.save()
            class Outer:
                class Meta:
                    def go(self): pass
                meta = Meta()
                def use(self):
                    self.meta.go()
            def symbol():
                from .panel import Panel
                Panel.create()
            def qualified():
                import pkg.panel as source
                source.Panel.create()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Holder.use", "Outer.use"]), [
            "Holder.use -> Store.save receiver added", "Outer.use -> Outer.Meta.go receiver added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let creates = graph.edges.filter { byID[$0.callee]?.name.hasPrefix("Panel.create") == true }
        XCTAssertEqual(creates.count, 2)
        XCTAssertTrue(creates.allSatisfy { byID[$0.callee]?.path == "pkg/panel.py" && $0.resolution == .receiver })
    }

    func testNestedPythonNamesCannotSupplyModuleFactoriesOrGlobalConstructors() throws {
        let report = try analyzeMembers([
            ("pkg/impl.py", .python, "", "def make(): pass"),
            ("pkg/factory.py", .python, "", """
            from .impl import make
            class Fake:
                def save(self): pass
            def hidden():
                def make() -> Fake:
                    return Fake()
            """),
            ("pkg/client.py", .python, "", """
            class Store:
                def save(self): pass
            def outer(Store):
                def captured():
                    Store().save()
                captured()
            def client():
                from .factory import make
                make().save()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["captured", "client"]).filter { $0.contains("save") }, [
            "captured -> ?save - added", "client -> ?save - added"
        ])
    }

    func testLocalScriptClassFieldsAndNestedReadersKeepTheExactClass() throws {
        let report = try analyzeMembers([("local.ts", .typescript, "", """
        class Store { save() {} }
        class Pane { static make() {} draw() {} }
        export function build() {
            class Pane {
                private store = new Store()
                static make() {}
                draw() {}
                inside() { Pane.make(); new Pane().draw(); this.store.save() }
            }
            function nested() { Pane.make(); new Pane().draw() }
            let panes: Pane[] = []
            for (const pane of panes) pane.draw()
            nested()
            return new Pane()
        }
        """)])
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let names = graph.edges.filter { edge in
            let name = byID[edge.callee]?.name ?? ""
            return name.contains("make") || name.contains("draw") || name.contains("save")
        }
        XCTAssertEqual(names.count, 6)
        let pane = names.filter { byID[$0.callee]?.name.hasPrefix("Pane.") == true }
        XCTAssertEqual(pane.count, 5)
        XCTAssertTrue(pane.allSatisfy { (byID[$0.callee]?.range?.start.line ?? 0) > 1 && $0.resolution == .receiver })
        XCTAssertTrue(names.contains { byID[$0.callee]?.name == "Store.save()" && $0.resolution == .receiver })
        let inside = try changedEntityID("inside", in: "Pane", of: report)
        let save = try changedEntityID("save", in: "Store", of: report)
        XCTAssertTrue(MemberReferences.references(in: report.files).contains {
            $0.user == inside && $0.definer == save && $0.member == "save"
        })
    }

    func testLocalScriptFieldAnnotationsUseTheLexicalClass() throws {
        let report = try analyzeMembers([("local.ts", .typescript, "", """
        class Store { save() {} }
        export function build() {
            class Store { save() {} }
            class Helper {
                store: Store
                constructor(store: Store) { this.store = store }
                run() { this.store.save() }
            }
            return new Helper(new Store())
        }
        """)])
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edges = graph.edges.filter { byID[$0.caller]?.name == "Helper.run()" }
        XCTAssertEqual(edges.count, 1)
        let edge = try XCTUnwrap(edges.first)
        XCTAssertEqual(edge.resolution, .receiver)
        XCTAssertEqual(byID[edge.callee]?.name, "Store.save()")
        XCTAssertEqual(byID[edge.callee]?.range?.start.line, 2)
    }

    func testScriptTypeOnlyAndRuntimeImportsStayIndependent() throws {
        let report = try analyzeMembers([
            ("types.ts", .typescript, "", "export interface Shape { paint(): void }"),
            (
                "source.js",
                .javascript,
                "",
                "function helper() {} function start() {}\nmodule.exports = { helper, start }"
            ),
            ("model.ts", .typescript, "", "export class Model { static create() {} }"),
            ("barrel.ts", .typescript, "", "export { Model as lower } from './model'"),
            ("consumer.ts", .typescript, "", """
            import type { Shape as P } from './types'
            import type X = require('./source')
            import { lower } from './barrel'
            const P = require('./source')
            export function use(p: P) { P.helper(); p.paint(); X.start(); lower.create() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["use"]), [
            "use -> ?start - added", "use -> Model.create receiver added", "use -> Shape.paint receiver added",
            "use -> helper direct added"
        ])
    }

    func testOrderedCommonJSWritesAndIIFEFunctionsShareTheExportSurface() throws {
        let report = try analyzeMembers([
            ("source.js", .javascript, "", """
            function foo() {}
            function wrapped() {}
            module.exports = { foo };
            module.exports.foo = wrapped;
            """),
            ("inner.js", .javascript, "", """
            function helper() {}
            (() => { function helper() {} module.exports = helper })();
            """),
            ("use.js", .javascript, "", """
            const { foo: first } = require('./source')
            const selected = require('./source').foo
            const ns = require('./source')
            const inner = require('./inner')
            export function a() { first() }
            export function b() { selected() }
            export function c() { ns.foo() }
            export function d() { inner() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["a", "b", "c", "d"]), [
            "a -> wrapped direct added", "b -> wrapped direct added", "c -> wrapped direct added",
            "d -> helper direct added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let inner = try XCTUnwrap(graph.edges.first { byID[$0.caller]?.name == "d()" })
        XCTAssertEqual(byID[inner.callee]?.range?.start.line, 1)
    }

    func testScriptTransfersAndCallbackRebindingInvalidateStaleReceivers() throws {
        let report = try analyzeMembers([("callback.ts", .typescript, "", """
        class Slow { charge() {} }
        class Fast { charge() {} }
        declare function invoke(cb: () => unknown): unknown
        declare function noop(): void
        export function constructor() {
            let item = new Slow()
            new Promise(resolve => { item = new Fast(); resolve(0) })
            item.charge()
        }
        export function labeled(a: boolean) {
            let item = new Slow()
            const swap = () => { item = new Fast() }
            while (a) {
                blk: { if (a) break blk; return }
                swap()
                item.charge()
            }
        }
        export function loopHead(a: boolean, xs: {key?: unknown}[]) {
            let item = new Slow()
            const cb = () => { item = new Fast() }
            while (a) {
                for (const { key = invoke(cb) } of xs) {}
                item.charge()
            }
        }
        export function labeledContinue(a: boolean) {
            let item = new Slow()
            let cb = () => {}
            outer: while (a) {
                cb()
                item.charge()
                cb = () => { item = new Fast() }
                continue outer
            }
        }
        export function assignCallback() {
            let item = new Slow()
            let cb = () => { cb = () => { item = new Fast() } }
            cb()
            cb()
            item.charge()
        }
        export function logical() {
            let item = new Slow()
            let cb = () => { item = new Fast() }
            cb ??= noop
            cb ||= noop
            cb()
            item.charge()
        }
        export function logicalTaken() {
            let item = new Slow()
            let cb = () => { item = new Fast() }
            cb &&= noop
            cb()
            item.charge()
        }
        """)])
        XCTAssertEqual(
            callEdges(
                in: report,
                from: [
                    "constructor",
                    "labeled",
                    "labeledContinue",
                    "loopHead",
                    "assignCallback",
                    "logical",
                    "logicalTaken"
                ]
            )
            .filter { $0.contains("charge") },
            [
                "assignCallback -> ?charge - added",
                "constructor -> Fast.charge receiver added",
                "labeled -> ?charge - added",
                "labeledContinue -> ?charge - added",
                "logical -> ?charge - added",
                "logicalTaken -> Slow.charge receiver added",
                "loopHead -> ?charge - added"
            ]
        )
    }
}
