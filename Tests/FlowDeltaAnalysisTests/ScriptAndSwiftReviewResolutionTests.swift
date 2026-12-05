@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class ScriptAndSwiftReviewResolutionTests: XCTestCase {
    func testSwiftInitializersUseTheirOwnBindingAnnotations() throws {
        let report = try analyzeMembers([("Run.swift", .swift, "", """
        struct A { static func make() -> A { A() } }
        struct B { static func make() -> B { B() } }
        func multiple() {
            let a: () -> A = { return .make() }, b: () -> B = { return .make() }
            _ = (a, b)
        }
        func inferred() {
            let a: () -> A = { A() }, b = { B.make() }, c: () -> B = { return .make() }
            _ = (a, b, c)
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["multiple", "inferred"]).filter { $0.contains("make") }, [
            "inferred -> B.make receiver added",
            "multiple -> A.make receiver added",
            "multiple -> B.make receiver added"
        ])
        // The unannotated value has no context of its own, even between two annotated values.
        let probe = try analyzeMembers([("Probe.swift", .swift, "", """
        struct A { static func make() -> A { A() } }
        func probe() {
            let a: () -> A = { A() }, b = { return .make() }
            _ = (a, b)
        }
        """)])
        XCTAssertEqual(callEdges(in: probe, from: ["probe"]).filter { $0.contains("make") }, ["probe -> ?make - added"])
    }

    func testSwiftClosureResultTypeSkipsBothCommentKinds() throws {
        let report = try analyzeMembers([("Run.swift", .swift, "", """
        struct B { static func make() -> B { B() } }
        func block() {
            let f = { () -> /* result */ B in return .make() }
            _ = f
        }
        func line() {
            let f = { () -> // result
                B in return .make() }
            _ = f
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["block", "line"]), [
            "block -> B.make receiver added",
            "line -> B.make receiver added"
        ])
    }

    func testCommonJSCallableExportRequiresACompleteIdentifierExpression() throws {
        for expression in [
            "make /* factory */ ();",
            "make // factory\n();",
            "make /* trivia\n */ \n['member'];",
            "make\n+ another;",
            "make /* factory */ `tagged`;"
        ] {
            XCTAssertNil(MemberImports.scriptCommonJSExport(in: "module.exports = " + expression), expression)
        }
        for expression in ["make;", "make /* trailing */ ;", "make // trailing\nconst next = 1", "make\n"] {
            XCTAssertEqual(MemberImports.scriptCommonJSExport(in: "module.exports = " + expression), "make")
        }
        let report = try analyzeMembers([
            ("factory.js", .javascript, "", """
            function make() { return () => 'created'; }
            module.exports = make /* factory */ ();
            """),
            ("run.js", .javascript, "", "const helper = require('./factory');\nfunction run() { helper(); }")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> ?helper - added"])
    }

    func testCommentedExportsDoNotHideTheLiveReexportOrItsMemberDependency() throws {
        let barrel = """
        /*
        ; export { Widget } from './wrong';
        */
        const literal = `
        ; export { Widget } from './wrong';
        `;
        const regex = /[/*]/; export { Widget } from './right';
        """
        XCTAssertEqual(MemberImports.scriptReexports(in: barrel).map(\.module), ["./right"])
        let report = try analyzeMembers([
            ("barrel.ts", .typescript, "", barrel),
            ("right.ts", .typescript, "export class Widget {}", "export class Widget { Render() {} }"),
            ("wrong.ts", .typescript, "", "export class Widget { Render() {} }"),
            ("use.ts", .typescript, "import {Widget} from './barrel';", """
            import {Widget} from './barrel';
            export function use(widget: Widget) { widget.Render(); }
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edge = try XCTUnwrap(graph.edges.first { nodes[$0.caller]?.name == "use(widget: Widget)" })
        XCTAssertEqual(nodes[edge.callee]?.path, "right.ts")
        XCTAssertEqual(edge.resolution, .receiver)
        let reference = try XCTUnwrap(MemberReferences.references(in: report.files).first)
        XCTAssertEqual(report.entityChanges.first { $0.entityID == reference.definer }?.new?.path, "right.ts")
    }

    func testRegexContextPreservesExportsAndDoesNotMistakeDivisionForARegex() {
        let fragments = [
            "function make() { return /[/*]/; }",
            "function make() { throw /[/*]/; }",
            "function make() { if (ready) /[/*]/.test(input); }",
            "function make() {}\n/[/*]/.test(input);",
            "function make() { return size\n / scale; /*\n; export * from './wrong';\n*/ }",
            "function make() { return object.return / scale; /*\n; export * from './wrong';\n*/ }",
            "const ratio = {}\n / scale; /*\n; export * from './wrong';\n*/",
            "const ratio = function() {}\n / scale; /*\n; export * from './wrong';\n*/",
            "const element = <div></div>; /*\n; export * from './wrong';\n*/"
        ]
        for fragment in fragments {
            XCTAssertEqual(MemberImports.scriptCommonJSExport(in: fragment + "\nmodule.exports = make;"), "make")
            let reexports = MemberImports.scriptReexports(in: fragment + "\nexport { Widget } from './right';")
            XCTAssertEqual(reexports.map(\.module), ["./right"], fragment)
        }
    }

    func testNestedTemplateExpressionsKeepTheirContentsOutOfModuleScanning() {
        let fragments = [
            #"const value = `prefix ${"`"} suffix`;"#,
            #"""
            const value = `
            ; module.exports = wrong;
            ; export * from './wrong';
            ${{ fragment: `nested ${"`"}`, regex: /[/*]/ /* } */ }.fragment}
            \` \${escaped}
            `;
            """#
        ]
        for fragment in fragments {
            XCTAssertEqual(MemberImports.scriptCommonJSExport(in: fragment + "\nmodule.exports = make;"), "make")
            let reexports = MemberImports.scriptReexports(in: fragment + "\nexport * from './right';")
            XCTAssertEqual(reexports.map(\.module), ["./right"], fragment)
        }
    }

    func testCompactReexportsKeepTheirNamedStarNamespaceAndTypeBindings() {
        let text = """
        export/* comment */{ Widget as Card } from './named';
        export*from './star';
        export*as ns from './namespace';
        export * as spaced from './spaced';
        export type/* comment */*from './types';
        export// comment
        { Button } from './line';
        exported = './wrong';
        export { Local }
        export*from './last';
        """
        let expected = [
            MemberModuleImport(module: "./named", names: ["Card": "Widget"]),
            MemberModuleImport(module: "./star", importsAll: true),
            MemberModuleImport(module: "./namespace", namespaces: ["ns"]),
            MemberModuleImport(module: "./spaced", namespaces: ["spaced"]),
            MemberModuleImport(module: "./types", importsAll: true),
            MemberModuleImport(module: "./line", names: ["Button": "Button"]),
            MemberModuleImport(module: "./last", importsAll: true)
        ]
        XCTAssertEqual(MemberImports.scriptReexports(in: text), expected)
    }

    func testACompactReexportMakesADeclarationFileAModule() throws {
        let report = try analyzeMembers([
            ("entry.d.ts", .typescript, "", "export*from './other';\ninterface Hidden { width: number }"),
            ("use.ts", .typescript, "", "export function use(value: Hidden) { return value.width; }")
        ])

        XCTAssertTrue(MemberReferences.references(in: report.files).isEmpty)
    }

    func testScriptLoopAssignmentsKeepTheOuterReceiverType() throws {
        let report = try analyzeMembers([
            ("types.ts", .typescript, "", "export class Panel { Render() {} }; export class Other { Render() {} }"),
            ("use.ts", .typescript, "", """
            import {Panel, Other} from './types';
            export function assigned(panel: Panel, panels: Panel[]) {
                for (panel of panels) { panel.Render(); }
            }
            export function declared(panel: Panel, others: Other[]) {
                for (const panel of others) { panel.Render(); }
                panel.Render();
            }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["assigned", "declared"]), [
            "assigned -> Panel.Render receiver added",
            "declared -> ?Render - added",
            "declared -> Panel.Render receiver added"
        ])
        XCTAssertEqual(MemberReferences.references(in: report.files).filter { $0.member == "Render" }.count, 2)
        let script = try analyzeMembers([("loop.js", .javascript, "", """
        class Panel { Render() {} }
        function read(values) {
            let panel = new Panel();
            for (panel of values) { panel.Render(); }
        }
        """)])
        XCTAssertTrue(callEdges(in: script, from: ["read"]).contains("read -> Panel.Render receiver added"))
    }
}
