@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

final class PR39ResolutionTests: XCTestCase {
    func testAnUnchangedCallerUsesEachRevisionsPropertyFacts() throws {
        let base = """
        class Old { save() {} }
        class New { save() {} }
        class Controller { store: Old; }
        function run(c: Controller) { c.store.save(); }
        """
        let target = base.replacingOccurrences(of: "store: Old", with: "store: New")
        let report = try analyzeMembers([("run.ts", .typescript, base, target)])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> New.save receiver added",
            "run -> Old.save receiver removed"
        ])
    }

    func testUnchangedPropertyReceiversCancelWhileExtraReadsCount() throws {
        let base = "function run(c: Controller) { c.store.save(); return 1; }"
        let types: MemberSource = (
            "types.ts", .typescript,
            "export class Store { save() { return 1; } }\nexport class Controller { store: Store; }",
            "export class Store { save(flag = true) { return flag; } }\nexport class Controller { store: Store; }"
        )
        let header = "import { Controller } from './types';\n"
        let unchanged = try analyzeMembers([types, (
            "run.ts", .typescript, header + base, header + base.replacingOccurrences(of: "return 1", with: "return 2")
        )])
        XCTAssertEqual(callEdges(in: unchanged, from: ["run"]), ["run -> Store.save receiver retained"])
        XCTAssertFalse(MemberReferences.references(in: unchanged.files).contains { $0.member == "save" })
        XCTAssertFalse(FlowStackPlanner.plan(unchanged).edges.flatMap(\.dependencies).contains { $0.reason == .member })

        let extra = try analyzeMembers([types, (
            "run.ts", .typescript, header + base, header + """
            function run(c: Controller) { c.store.save(); c.store.save(); return 1; }
            """
        )])
        let references = MemberReferences.references(in: extra.files).filter { $0.member == "save" }
        XCTAssertEqual(references.map(\.definer), try [changedEntityID("save", in: "Store", of: extra)])
    }

    func testTheLatestRequireFormWinsAndDestructuringReadsTheExports() throws {
        let report = try analyzeMembers([
            ("factory.js", .javascript, "", """
            function whole() {}
            function create() {}
            function build() {}
            module.exports = whole;
            module.exports.create = build;
            """),
            ("use.js", .javascript, "", """
            var wholeThenProperty = require('./factory');
            var wholeThenProperty = require('./factory').create;
            var propertyThenWhole = require('./factory').create;
            var propertyThenWhole = require('./factory');
            var preserved = require('./factory').create;
            var preserved;
            var replaced = require('./factory');
            var replaced = 1;
            const { create: named, unknown: missing } = require('./factory');
            function first() { wholeThenProperty(); preserved(); named(); }
            function second() { propertyThenWhole(); replaced(); missing(); }
            """),
            ("esm.js", .javascript, "", """
            export { build as create } from './unused';
            export function runES() {}
            """),
            ("named.js", .javascript, "", "import { runES as run } from './esm'; function named() { run(); }")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["first", "named", "second"]), [
            "first -> build direct added",
            "named -> runES direct added",
            "second -> ?missing - added",
            "second -> ?replaced - added",
            "second -> whole direct added"
        ])
    }

    func testCommonJSPropertiesUseTheCurrentAliasAndCountBracketWrites() throws {
        let fixtures: [MemberSource] = [
            ("factory.js", .javascript, "", """
            function live() {}
            function decoy() {}
            function kept() {}
            function early() {}
            function late() {}
            exports.live = live;
            exports = {};
            exports.detached = decoy;
            module['exports']['kept'] = kept;
            exports = module.exports;
            exports['again'] = kept;
            module.exports.changed = early;
            module.exports["changed"] = late;
            module.exports.ambiguous = early;
            if (flag) module.exports["ambiguous"] = late;
            """),
            ("use.js", .javascript, "", """
            const { detached, changed, live, kept, again, ambiguous } = require('./factory');
            function run() { detached(); changed(); live(); kept(); again(); ambiguous(); }
            """)
        ]
        let report = try analyzeMembers(fixtures)
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?ambiguous - added",
            "run -> ?detached - added",
            "run -> kept direct added",
            "run -> late direct added",
            "run -> live direct added"
        ])
    }

    func testStringDefaultExportsAreValuesWhileIdentifierAndDeclarationExportsResolve() throws {
        let report = try analyzeMembers([
            ("literal.js", .javascript, "", "function make() {}\nexport default 'make';"),
            ("reference.js", .javascript, "", "function referenced() {}\nexport default referenced;"),
            ("declaration.js", .javascript, "", "export default function named() {}"),
            ("use.js", .javascript, "", """
            import literal from './literal';
            import reference from './reference';
            import declaration from './declaration';
            function run() { literal(); reference(); declaration(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?literal - added", "run -> named direct added", "run -> referenced direct added"
        ])
    }

    func testRootAndNestedDirectoryIndexesSupportCallsAndTypedReceivers() throws {
        let report = try analyzeMembers([
            ("index.ts", .typescript, "", "export { Widget } from './widget'; export function rootHelper() {}"),
            ("widget.ts", .typescript, "", "export class Widget { paint() {} }"),
            ("run.ts", .typescript, "", """
            import { Widget, rootHelper } from './';
            export function root(w: Widget) { w.paint(); rootHelper(); }
            """),
            ("src/index.ts", .typescript, "", "export class Button { click() {} }"),
            ("src/run.ts", .typescript, "", """
            import { Button } from '.';
            export function nested(button: Button) { button.click(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["root", "nested"]), [
            "nested -> Button.click receiver added",
            "root -> Widget.paint receiver added",
            "root -> rootHelper direct added"
        ])
    }

    func testExplicitNamespacesWinOverStarsAndCompetingStarsRemainAmbiguous() throws {
        let libraries: [MemberSource] = [
            ("right.ts", .typescript, "", "export class Widget { paint() {} }"),
            ("wrong.ts", .typescript, "", "export class Widget { paint() {} }"),
            ("one.ts", .typescript, "", "export * as api from './right';"),
            ("two.ts", .typescript, "", "export * as api from './wrong';"),
            ("use.ts", .typescript, "", """
            import { api } from './barrel';
            export function run(widget: api.Widget) { widget.paint(); }
            """)
        ]
        let ambiguous = try analyzeMembers(libraries + [
            ("barrel.ts", .typescript, "", "export * from './one'; export * from './two';")
        ])
        XCTAssertEqual(callEdges(in: ambiguous, from: ["run"]), ["run -> ?paint - added"])
        let explicit = try analyzeMembers(libraries + [
            ("barrel.ts", .typescript, "", "export * from './two'; export * as api from './right';")
        ])
        XCTAssertEqual(callEdges(in: explicit, from: ["run"]), ["run -> Widget.paint receiver added"])
        let graph = try XCTUnwrap(explicit.callGraph)
        let callees = Set(graph.edges.map(\.callee))
        XCTAssertEqual(graph.nodes.filter { callees.contains($0.id) }.compactMap(\.path), ["right.ts"])
    }

    func testExplicitLocalAndNamedExportsHideStarsWhenTheBarrelIsSupplemental() throws {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let sources: [(String, String)] = [
            ("right.ts", "export class Named { paint() {} }"),
            ("wrong.ts", "export class Named { paint() {} } export class Local { paint() {} }"),
            ("use.ts", """
            import { Named, Local } from './barrel';
            export function named(value: Named) { value.paint(); }
            export function local(value: Local) { value.paint(); }
            """)
        ]
        let files = sources.map { path, text in
            let source = SourceSnapshot(path: path, revision: target, language: .typescript, text: text)
            let attached = source.with(
                scriptModuleReexports: ["barrel.ts": [
                    MemberModuleImport(module: "./wrong", importsAll: true),
                    MemberModuleImport(module: "./right", names: ["Named": "Named"])
                ]],
                scriptModuleExplicitExports: ["barrel.ts": ["Local"]]
            )
            return FileComparison(old: nil, new: path == "use.ts" ? attached : source)
        }
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: files))
        XCTAssertEqual(callEdges(in: report, from: ["local", "named"]), [
            "local -> ?paint - added",
            "named -> Named.paint receiver added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let exact = Set(graph.edges.filter { $0.resolution == .receiver }.map(\.callee))
        XCTAssertEqual(graph.nodes.filter { exact.contains($0.id) }.compactMap(\.path), ["right.ts"])
    }

    func testScriptReceiverAssignmentsAndControlFlowJoinsFollowTheBinding() throws {
        let report = try analyzeMembers([("run.js", .javascript, "", """
        class Panel { draw() {} }
        class Other { draw() {} }
        function straight() {
            let value = new Panel();
            value.draw();
            { value = new Other(); }
            value.draw();
        }
        function conditional(flag) {
            let value = new Panel();
            if (flag) { value = new Other(); value.draw(); }
            value.draw();
        }
        function converges(flag) {
            let value = new Panel();
            if (flag) value = new Other(); else value = new Other();
            value.draw();
        }
        function lexical() {
            let value = new Panel();
            { let value = new Other(); value.draw(); }
            value.draw();
        }
        function classicLoop(flag) {
            let value = new Panel();
            for (; flag; value = new Other()) {}
            value.draw();
        }
        function ternary(flag) {
            let value = new Panel();
            flag ? value = new Other() : 0;
            value.draw();
        }
        """)])
        XCTAssertEqual(
            drawEdges(in: report, from: ["straight", "conditional", "converges", "lexical", "classicLoop", "ternary"]),
            [
                "classicLoop -> ?draw - added",
                "conditional -> ?draw - added",
                "conditional -> Other.draw receiver added",
                "converges -> Other.draw receiver added",
                "lexical -> Other.draw receiver added",
                "lexical -> Panel.draw receiver added",
                "straight -> Other.draw receiver added",
                "straight -> Panel.draw receiver added",
                "ternary -> ?draw - added"
            ]
        )
    }

    func testVarLoopReceiversAreJoinedWhileLetAndConstStayInTheLoop() throws {
        let report = try analyzeMembers([("loop.js", .javascript, "", """
        class Panel { draw() {} }
        class Other { draw() {} }
        function run() {
            var value = new Panel();
            { for (var value of [new Other()]) value.draw(); }
            value.draw();
        }
        function same() {
            var value = new Panel();
            for (var value of [new Panel()]) {}
            value.draw();
        }
        function block() {
            let value = new Panel();
            for (const value of [new Other()]) value.draw();
            for (let value of [new Other()]) value.draw();
            value.draw();
        }
        """)])
        XCTAssertEqual(drawEdges(in: report, from: ["run", "same", "block"]), [
            "block -> Other.draw receiver added",
            "block -> Panel.draw receiver added",
            "run -> ?draw - added",
            "run -> Other.draw receiver added",
            "same -> Panel.draw receiver added"
        ])
    }

    func testShadowedScriptConstructorsDoNotResolveToTheModuleClass() throws {
        let report = try analyzeMembers([("run.js", .javascript, "", """
        class Panel { draw() {} }
        function parameter(Panel) { const value = new Panel(); value.draw(); }
        function destructured({ Panel }) { const value = new Panel(); value.draw(); }
        function local() { const Panel = factory(); const value = new Panel(); value.draw(); }
        function unbound() { const value = new Panel(); value.draw(); }
        """)])
        XCTAssertEqual(
            drawEdges(in: report, from: ["parameter", "destructured", "local", "unbound"]),
            [
                "destructured -> ?draw - added",
                "local -> ?draw - added",
                "parameter -> ?draw - added",
                "unbound -> Panel.draw receiver added"
            ]
        )
    }

    func testPythonPropertyConstructorAndNestedSelfUseTheMethodScope() throws {
        let report = try analyzeMembers([("run.py", .python, "", """
        class Panel:
            def draw(self): pass
        class Other:
            def draw(self): pass
        class Controller:
            def __init__(self):
                self.value = Panel()
                def dormant(self):
                    self.value: Other
            def run(self):
                self.value.draw()
        class Shadowed:
            def __init__(self, Panel):
                self.value = Panel()
            def run(self):
                self.value.draw()
        class Local:
            def __init__(self):
                Panel = make()
                self.value = Panel()
            def run(self):
                self.value.draw()
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Controller.run", "Local.run", "Shadowed.run"]), [
            "Controller.run -> Panel.draw receiver added",
            "Local.run -> ?draw - added",
            "Shadowed.run -> ?draw - added"
        ])
    }

    func testInstancePropertyCallsOnlyMatchInstanceScriptMethods() throws {
        let report = try analyzeMembers([
            ("run.ts", .typescript, "", """
            class Both { static ping(flag = true) {} ping() {} }
            class StaticOnly { static ping() {} }
            class App {
                both: Both;
                only: StaticOnly;
                run() { this.both.ping(); }
                external() { this.only.ping(); }
            }
            """),
            ("run.py", .python, "", """
            class Worker:
                @staticmethod
                def ping(): pass
            class App:
                value: Worker
                def run(self):
                    self.value.ping()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["App.run", "App.external"]), [
            "App.external -> ?ping - added",
            "App.run -> Both.ping receiver added",
            "App.run -> Worker.ping receiver added"
        ])
        let caller = try changedEntityID("external", in: "App", of: report)
        XCTAssertFalse(MemberReferences.references(in: report.files)
            .contains { $0.user == caller && $0.member == "ping" })
    }

    func testFlatSwiftExtensionPropertiesResolveOnlyForAUniqueNominalOwner() throws {
        let files: [MemberSource] = [
            ("Types.swift", .swift, "", """
            struct Actual { func ship() {} }
            struct Order { let item: Actual }
            """),
            ("More.swift", .swift, "", "extension Actual { var next: Actual { self } }"),
            ("Run.swift", .swift, "", "func run(order: Order) { order.item.next.ship() }")
        ]
        let exact = try analyzeMembers(files)
        XCTAssertEqual(callEdges(in: exact, from: ["run"]), ["run -> Actual.ship receiver added"])
        let duplicate = try analyzeMembers(files + [("Other.swift", .swift, "", "struct Actual {}")])
        XCTAssertEqual(callEdges(in: duplicate, from: ["run"]), ["run -> ?ship - added"])
        let separated = try analyzeMembers(files.map { source in
            let module = source.path == "More.swift" ? "Other" : "Main"
            return ("Sources/\(module)/\(source.path)", source.language, source.old, source.new)
        })
        XCTAssertEqual(callEdges(in: separated, from: ["run"]), ["run -> ?ship - added"])
    }

    private func drawEdges(in report: RevisionFlowDeltaReport, from callers: Set<String>) -> [String] {
        callEdges(in: report, from: callers).filter { $0.contains(".draw ") || $0.contains("?draw ") }
    }
}
