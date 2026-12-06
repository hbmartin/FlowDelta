@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class OutstandingReviewResolutionTests: XCTestCase {
    func testPythonModuleRebindingDoesNotDependOnAnUnrelatedImport() throws {
        let source = """
        def check(): return 1
        check = None
        def run(): return check()
        """
        let report = try analyzeMembers([("run.py", .python, source, "import os\n" + source)])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> ?check - retained"])
        XCTAssertEqual(
            CallGraphBuilder().build(files: report.files, limits: .default),
            report.callGraph
        )
    }

    func testPythonDefaultsAndDecoratorsBindInTheirEvaluationScope() throws {
        for expression in [
            "factory = lambda arg=(check := replacement): arg",
            "def nested(arg=(check := replacement)): return arg",
            "@(check := replacement)\ndef nested(): pass"
        ] {
            let exact = try analyzeMembers([
                ("one.py", .python, "", "def check(): pass"),
                ("run.py", .python, "", """
                from one import check
                def replacement(): pass
                \(expression)
                def run(): return check()
                """)
            ])
            XCTAssertEqual(callEdges(in: exact, from: ["run"]), ["run -> ?check - added"], expression)
            let nested = expression.split(separator: "\n").joined(separator: "\n    ")
            let local = try analyzeMembers([
                ("one.py", .python, "", "def check(): pass"),
                ("run.py", .python, "", """
                from one import check
                def replacement(): pass
                def run():
                    \(nested)
                    return check()
                """)
            ])
            XCTAssertEqual(callEdges(in: local, from: ["run"]), ["run -> ?check - added"], expression)
        }
    }

    func testPythonComprehensionAndLoopReceiversRespectTheIterableType() throws {
        let report = try analyzeMembers([("run.py", .python, "", """
        class Old:
            def checkout(self): pass
        class Cart:
            def checkout(self): pass
        def comp(cart: Old, carts: list[Cart]):
            values = [cart.checkout() for cart in carts]
            cart.checkout()
        def loop(cart: Old, carts: list[Cart]):
            for cart in carts:
                cart.checkout()
            cart.checkout()
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["comp", "loop"]), [
            "comp -> Cart.checkout receiver added",
            "comp -> Old.checkout receiver added",
            "loop -> ?checkout - added",
            "loop -> Cart.checkout receiver added"
        ])
    }

    func testPythonClassLambdaDefaultsShadowOnlyAfterEvaluation() throws {
        let report = try analyzeMembers([
            ("one.py", .python, "", "def check(): pass"),
            ("run.py", .python, "", """
            from one import check
            def replacement(): pass
            def run():
                class Inner:
                    before = check()
                    factory = lambda arg=(check := replacement): arg
                    after = check()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> ?check - added", "run -> check direct added"])
    }

    func testGoTupleAndRangeReceiversOrderTheDeclaredMember() throws {
        let types = "package app\ntype Panel struct{}\n"
        let start = """
        package app
        func build() (p *Panel, err error) { return nil, nil }
        """
        let report = try analyzeMembers([
            ("panel.go", .go, types, types + "func (*Panel) Render() {}"),
            ("foreign/panel.go", .go, "", "package foreign\ntype Panel struct{}\nfunc (Panel) Render() {}"),
            ("run.go", .go, start, start + """

            func Tuple() { p, err := build(); _ = err; p.Render() }
            func Range(items []*Panel) { for _, p := range items { p.Render() } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Tuple", "Range"]).filter { $0.contains("Render") }, [
            "Range -> *Panel.Render receiver added", "Tuple -> *Panel.Render receiver added"
        ])
        let definer = try XCTUnwrap(report.entityChanges.first {
            $0.new?.path == "panel.go" && $0.new?.name == "Render"
        }?.entityID)
        XCTAssertEqual(
            Set(MemberReferences.references(in: report.files).filter { $0.member == "Render" }.map(\.definer)),
            [definer]
        )
    }

    func testGoFunctionLiteralDoesNotReadTheOuterParametersMethods() throws {
        let report = try analyzeMembers([
            ("old.go", .go, "package app\ntype Old struct{}", "package app\ntype Old struct{}\nfunc (Old) Launch(){}"),
            ("new.go", .go, "package app\ntype New struct{}", "package app\ntype New struct{}\nfunc (New) Launch(){}"),
            ("run.go", .go, "", """
            package app
            func Run(srv Old) { go func(srv New) { srv.Launch() }(New{}) }
            """)
        ])
        let user = try changedEntityID("Run", in: report)
        let launch = try changedEntityID("Launch", in: "New", of: report)
        let references = MemberReferences.references(in: report.files)
            .filter { $0.user == user && $0.member == "Launch" }
        XCTAssertEqual(references.map(\.definer), [launch])
    }

    func testImportedGoFactoryResultsDoNotUseSamePackageMethodHints() throws {
        let report = try analyzeMembers([("run.go", .go, "", """
        package app
        import "example.com/factory"
        type Parcel struct{}
        func (Parcel) Deliver() {}
        func Fresh() {
            p, err := factory.New()
            if err != nil { return }
            p.Deliver()
        }
        func Shadows(p Parcel) {
            {
                p := factory.New()
                p.Deliver()
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Fresh", "Shadows"]).filter { $0.contains("Deliver") }, [
            "Fresh -> ?Deliver - added", "Shadows -> ?Deliver - added"
        ])
    }

    func testGoUppercasePackageVariableIsAValueReceiver() throws {
        let report = try analyzeMembers([("run.go", .go, "", """
        package app
        type Store struct{}
        func (Store) Save() {}
        type Owner struct{ Store Store }
        var Active = Owner{}
        func Run() { Active.Store.Save() }
        """)])
        XCTAssertTrue(callEdges(in: report, from: ["Run"]).contains("Run -> Store.Save receiver added"))
    }

    func testChainedReceiverTypesComeFromPropertiesAcrossFiles() throws {
        let report = try analyzeMembers([
            ("store.ts", .typescript, "", "export class Store { save() {} }"),
            ("decoy.ts", .typescript, "", "export class Decoy { save() {} }"),
            ("controller.ts", .typescript, "", """
            import { Store } from "./store";
            export class Controller { store: Store = new Store(); }
            """),
            ("run.ts", .typescript, "", """
            import { Controller } from "./controller";
            import { Decoy } from "./decoy";
            export function use(controller: Controller, store: Decoy) { controller.store.save(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["use"]), ["use -> Store.save receiver added"])
        let save = try changedEntityID("save", in: "Store", of: report)
        XCTAssertEqual(
            MemberReferences.references(in: report.files).filter { $0.member == "save" }.map(\.definer),
            [save]
        )
    }

    func testSelfAndStaticPropertyChainsDoNotUseSimilarlyNamedLocals() throws {
        let report = try analyzeMembers([
            ("run.swift", .swift, "", """
            struct Store { func save() {} }
            struct Decoy { func save() {} }
            struct Coordinator {
                let store: Store
                func read(store: Decoy) { self.store.save() }
            }
            struct Manager {
                static let shared = Manager()
                func refresh() {}
            }
            func runManager() { Manager.shared.refresh() }
            """),
            ("view.js", .javascript, "", """
            class Panel { draw() {} }
            class Widget { draw() {} }
            class View {
                panel = new Panel();
                render(panel) { this.panel.draw(); }
            }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Coordinator.read", "runManager", "View.render"]), [
            "Coordinator.read -> Store.save receiver added",
            "View.render -> Panel.draw receiver added",
            "runManager -> Manager.refresh receiver added"
        ])
    }

    func testChainedGoFieldsAndPythonAttributesUseTheirTypes() throws {
        let report = try analyzeMembers([
            ("run.go", .go, "", """
            package app
            type Store struct{}
            type Other struct{}
            func (Store) Save() {}
            func (Other) Save() {}
            type Controller struct{ store *Store }
            func Run(c Controller, store Other) { c.store.Save() }
            """),
            ("run.py", .python, "", """
            class Store:
                def save(self): pass
            class Other:
                def save(self): pass
            class Controller:
                def __init__(self):
                    self.store = Store()
                def run(self, store: Other):
                    self.store.save()
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Run", "Controller.run"]), [
            "Controller.run -> Store.save receiver added", "Run -> Store.Save receiver added"
        ])
    }

    func testCommonJSPropertyRequireUsesTheAssignedExportAndSkipsUncalledFunctions() throws {
        let report = try analyzeMembers([
            ("factory.js", .javascript, "", """
            function whole() {}
            function make() {}
            function misleading() {}
            module.exports = whole;
            module.exports.create = make;
            function dormant() { module.exports.create = misleading; }
            """),
            ("unused.js", .javascript, "", "function wrong() {}\nfunction dormant() { module.exports = wrong; }"),
            ("run.js", .javascript, "", """
            const create = require('./factory').create;
            const unknown = require('./factory').unknown;
            const factory = require('./factory');
            const unused = require('./unused');
            function run() { create(); unknown(); factory(); unused(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?unknown - added", "run -> ?unused - added", "run -> make direct added", "run -> whole direct added"
        ])
    }

    func testCommonJSAssignmentsInAnUnconditionalBlockCanSupplyExports() throws {
        let facts = try XCTUnwrap(MemberImports.scriptModuleFacts(
            in: "{ module.exports = {}; module.exports.make = make; }",
            language: .javascript,
            path: "factory.js"
        ))
        XCTAssertNil(facts.commonJSExport)
        XCTAssertEqual(facts.commonJSProperties, ["make": "make"])
        let conditional = try XCTUnwrap(MemberImports.scriptModuleFacts(
            in: "module.exports = first; enabled && (module.exports = second);",
            language: .javascript,
            path: "factory.js"
        ))
        XCTAssertNil(conditional.commonJSExport)
    }

    func testScriptNamespaceAndQuotedBarrelsLeadToTheExactType() throws {
        let report = try analyzeMembers([
            ("right.ts", .typescript, "", #"class Frame { render() {} } export { Frame as "a-b" };"#),
            ("wrong.ts", .typescript, "", "export class Frame { render() {} }"),
            ("first.ts", .typescript, "", #"export { "a-b" as Frame } from './right';"#),
            ("public.ts", .typescript, "", "export * as ns from './first';"),
            ("use.ts", .typescript, "", """
            import { ns as model } from './public';
            export function use(frame: model.Frame) { frame.render(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["use"]), ["use -> Frame.render receiver added"])
        let graph = try XCTUnwrap(report.callGraph)
        let resolved = graph.edges.filter { $0.resolution == .receiver }.map(\.callee)
        XCTAssertEqual(graph.nodes.filter { resolved.contains($0.id) }.compactMap(\.path), ["right.ts"])
    }

    func testScriptRecoveryKeepsOnlyCompleteFileScopeExports() throws {
        let splitSource = """
        export
        type { Type } from './named';
        export
        type * from './star';
        export
        interface Marker {}
        """
        let splits = try XCTUnwrap(MemberImports.scriptModuleFacts(
            in: splitSource, language: .typescript, path: "entry.d.ts"
        ))
        XCTAssertTrue(splits.isModule)
        XCTAssertEqual(splits.reexports.map(\.module), ["./named", "./star"])
        let declaration = try XCTUnwrap(MemberImports.scriptModuleFacts(
            in: "export\ninterface Marker {}", language: .typescript, path: "entry.d.ts"
        ))
        XCTAssertTrue(declaration.isModule)
        let damaged = """
        function unfinished() {
            export * from './nested';
        export { Thing } from './live';
        """
        let recovered = try XCTUnwrap(MemberImports.scriptModuleFacts(
            in: damaged, language: .typescript, path: "entry.ts"
        ))
        XCTAssertEqual(recovered.reexports.map(\.module), ["./live"])
        let ambiguous = """
        interface Hidden {}
        declare global { interface Visible {} }
        function unfinished() {
            export * from './nested';
        """
        let uncertain = try XCTUnwrap(MemberImports.scriptModuleFacts(
            in: ambiguous, language: .typescript, path: "entry.d.ts"
        ))
        XCTAssertEqual(uncertain.scope, .uncertain)
        XCTAssertEqual(uncertain.globalRanges.count, 1)
    }

    func testFakeScriptImportsAndDefaultsCannotSupplyEdges() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function wrong() {}
            function right() {}
            const text = `
            export default wrong;
            `;
            export default right;
            """),
            ("run.js", .javascript, "", """
            import live from './lib';
            const text = `
            import { wrong } from './lib';
            `;
            function run() { live(); wrong(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> ?wrong - added", "run -> right direct added"])
    }
}
