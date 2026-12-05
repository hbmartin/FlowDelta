@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class ReviewResolutionTests: XCTestCase {
    func testTypesInGoAndPythonSignaturesDoNotShadowTheirImports() throws {
        let report = try analyzeMembers([
            ("config/config.go", .go, "", "package config\ntype Config struct{}\nfunc Validate() {}"),
            ("app/run.go", .go, "", """
            package app
            import "example.org/review/config"
            func Run(cfg config.Config) { config.Validate() }
            func Scoped() {
                config.Validate()
                { config := struct{}{}; _ = config }
            }
            """),
            ("config.py", .python, "", "class Config: pass\ndef validate(): pass"),
            ("run.py", .python, "", """
            import config
            def run(cfg: config.Config):
                config.validate()
            def shadow(config):
                config.validate()
            """)
        ], goPackages: ["config/config.go": "example.org/review/config"])

        XCTAssertEqual(callEdges(in: report, from: ["Run", "Scoped", "run", "shadow"]), [
            "Run -> Validate direct added",
            "Scoped -> Validate direct added",
            "run -> validate direct added",
            "shadow -> ?validate - added"
        ])
    }

    func testPythonModuleImportsFindControlFlowBlocksAndPreserveScope() throws {
        let report = try analyzeMembers([
            ("one.py", .python, "", "def verify(): pass\ndef check(): pass\ndef inspect(): pass"),
            ("two.py", .python, "", "def verify(): pass"),
            ("run.py", .python, "", """
            try:
                import one as selected
            except ImportError:
                raise
            if True:
                from one import check
            class Hidden:
                import two as selected
            def run():
                selected.verify()
                selected.inspect()
                check()
            def other():
                import two as selected
                selected.verify()
            if flag:
                import one as ambiguous
            else:
                import two as ambiguous
            def uncertain():
                ambiguous.verify()
            """)
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edges = graph.edges.filter { nodes[$0.caller]?.name == "run()" }

        XCTAssertEqual(edges.count, 3)
        for edge in edges {
            XCTAssertEqual(nodes[edge.callee]?.path, "one.py")
            XCTAssertEqual(edge.resolution, .direct)
        }
        XCTAssertEqual(callEdges(in: report, from: ["uncertain"]), ["uncertain -> ?verify - added"])
    }

    func testCommonJSCallableExportCanBeRenamedAndWholeModuleStillSupportsMembers() throws {
        let report = try analyzeMembers([
            ("helper.js", .javascript, "", """
            function implementation() {}
            function inspect() {}
            module.exports = implementation;
            module.exports.inspect = inspect;
            """),
            ("object.js", .javascript, "", """
            function object() {}
            module.exports = object; module.exports = {object};
            """),
            ("run.js", .javascript, "", """
            const helper = require('./helper');
            const object = require('./object');
            function run() { helper(); helper.inspect(); object(); }
            function shadow(helper) { helper(); }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["run", "shadow"]), [
            "run -> ?object - added",
            "run -> implementation direct added",
            "run -> inspect direct added",
            "shadow -> ?helper - added"
        ])
    }

    func testGoLocalsUseTheirOwnTypesOnEachSideInsteadOfThePackageBinding() throws {
        let declarations = """
        package service
        type Old struct{}
        type New struct{}
        func (Old) Launch() {}
        func (New) Launch() {}
        var srv Old
        """
        let callers = """
        package service
        func Run() { srv := NewServer(); srv.Launch() }
        func Local() { srv := New{}; srv.Launch() }
        func Param(srv New) { srv.Launch() }
        func Scoped() {
            { var srv New; srv.Launch() }
            srv.Launch()
        }
        """
        let report = try analyzeMembers([
            (
                "service.go",
                .go,
                declarations + "\nfunc NewServer() Old { return Old{} }",
                declarations + "\nfunc NewServer() New { return New{} }"
            ),
            ("run.go", .go, callers, callers)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Local", "Param", "Run", "Scoped"]), [
            "Local -> New.Launch receiver retained",
            "Param -> New.Launch receiver retained",
            "Run -> New.Launch receiver added",
            "Run -> NewServer direct retained",
            "Run -> Old.Launch receiver removed",
            "Scoped -> New.Launch receiver retained",
            "Scoped -> Old.Launch receiver retained"
        ])
    }

    func testChainedSelectionDoesNotUseALocalWithTheSameName() throws {
        let report = try analyzeMembers([
            ("Types.swift", .swift, "", """
            struct Wrong { func ship() {} }
            struct Actual { func ship() {} }
            struct Order { var item: Actual }
            enum Product { struct Box { static func build() {} } }
            """),
            ("Run.swift", .swift, "", """
            func run(order: Order, item: Wrong) {
                order.item.ship()
                Product.Box.build()
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> Actual.ship receiver added",
            "run -> Product.Box.build receiver added"
        ])
        let ship = try changedEntityID("ship", in: "Actual", of: report)
        let references = MemberReferences.references(in: report.files).filter { $0.member == "ship" }
        XCTAssertEqual(references.map(\.definer), [ship])
    }

    func testSwiftNestedBindingsShadowTheOuterTypeOnlyInsideTheirScope() throws {
        let report = try analyzeMembers([("a.swift", .swift, "", """
        struct Outer { func ship() {}; func ready() -> Bool { false } }
        struct Inner { func ship() {}; func ready() -> Bool { true } }
        func loop(item: Outer, items: [Inner]) { for item in items where item.ready() { item.ship() } }
        func closure(item: Outer) { [Inner()].forEach { item in item.ship() } }
        func typed(item: Outer) {
            let local = { (item: Inner) in item.ship() }
            local(Inner())
            item.ship()
        }
        func optional(item: Outer, other: Inner?) {
            if let item = other, item.ready() { item.ship() }
            item.ship()
        }
        """)])

        let edges = callEdges(in: report, from: ["loop", "closure", "typed", "optional"])
            .filter { $0.contains("ship") }
        XCTAssertEqual(edges, [
            "closure -> ?ship - added",
            "loop -> ?ship - added",
            "optional -> Inner.ship receiver added",
            "optional -> Outer.ship receiver added",
            "typed -> Inner.ship receiver added",
            "typed -> Outer.ship receiver added"
        ])
        XCTAssertEqual(callEdges(in: report, from: ["loop", "optional"]).filter { $0.contains("ready") }, [
            "loop -> ?ready - added",
            "optional -> Inner.ready receiver added"
        ])
    }

    func testArrowParametersDetermineMemberReadsAndDoNotEscapeTheArrow() throws {
        let report = try analyzeMembers([
            ("types.ts", .typescript, "", """
            export class Outer { ship() {} keep() {} }
            export class Inner { ship() {} }
            """),
            ("run.ts", .typescript, "", """
            import {Outer, Inner} from './types';
            export function run(item: Outer, items: Inner[]) {
                items.forEach((item: Inner) => item.ship());
                item.keep();
            }
            """)
        ])
        let ids = Dictionary(uniqueKeysWithValues: report.entityChanges.compactMap { change in
            change.new.map { ($0.id, $0.qualifiedName) }
        })
        let references = MemberReferences.references(in: report.files)

        XCTAssertEqual(Set(references.compactMap { ids[$0.definer] }), ["Inner.ship()", "Outer.keep()"])
        XCTAssertEqual(references.count, 2)
    }

    func testSwiftClosureReturnsUseTheirOwnContext() throws {
        let report = try analyzeMembers([("a.swift", .swift, "", """
        struct Outer { static func make() -> Outer { Outer() } }
        struct Inner { static func make() -> Inner { Inner() } }
        func consume(_ make: () -> Inner) {}
        func explicit() -> Outer {
            let local: () -> Inner = { return .make() }
            _ = local()
            return .make()
        }
        func contextual() -> Outer {
            consume { return .make() }
            return Outer()
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["explicit", "contextual"]).filter { $0.contains("make") }, [
            "contextual -> ?make - added",
            "explicit -> Inner.make receiver added",
            "explicit -> Outer.make receiver added"
        ])
    }

    func testNestedArgumentLabelIsNotAnImplicitPropertyRead() throws {
        let report = try analyzeMembers([("Box.swift", .swift, "", """
        struct Box {
            var width: Int { 1 }
            func withLabel() -> Int {
                func inner(width input: Int) -> Int { input }
                return inner(width: 2)
            }
            func read() -> Int {
                func inner(width input: Int) -> Int { input }
                return inner(width: width)
            }
        }
        """)])
        let references = MemberReferences.references(in: report.files)

        XCTAssertEqual(references.map(\.user), try [changedEntityID("read", in: report)])
        XCTAssertEqual(references.map(\.member), ["width"])
    }

    func testLocalExportsCannotBorrowTheNextStatementsModule() {
        for text in [
            "export { a, b }; export * from './z'",
            "export { a, b }\nexport * from './z'",
            "export { a, b };\nexport * from './z'"
        ] {
            let reexports = MemberImports.scriptReexports(in: text, language: .typescript, path: "barrel.ts")
            XCTAssertEqual(reexports.map(\.module), ["./z"], text)
            XCTAssertEqual(reexports.first?.names, [:], text)
            XCTAssertEqual(reexports.first?.importsAll, true, text)
        }
        let named = MemberImports.scriptReexports(
            in: "export {\n a as b /* comment */\n} from './z';", language: .typescript, path: "barrel.ts"
        )
        XCTAssertEqual(named.first?.names, ["b": "a"])
    }

    func testUntypedLoopReadStillOrdersTheOnlyNewMemberBeforeItsUse() throws {
        let report = try analyzeMembers([
            (
                "AReader.swift",
                .swift,
                "func read(_ cases: [Syntax]) -> String { \"\" }",
                """
                func read(_ cases: [Syntax]) -> String {
                    for branch in cases { return branch.flowCaseSourceHeader }
                    return ""
                }
                """
            ),
            (
                "ZSyntax.swift",
                .swift,
                "struct Syntax {}",
                "struct Syntax {}\nextension Syntax { var flowCaseSourceHeader: String { \"case\" } }"
            )
        ])
        let filesOnly = RevisionFlowDeltaReport(base: report.base, target: report.target, files: report.files)
        let plan = FlowStackPlanner.plan(filesOnly)
        let dependencies = plan.edges.flatMap(\.dependencies)

        XCTAssertEqual(dependencies.map(\.reason), [.member])
        XCTAssertEqual(dependencies.map(\.dependent), try [changedEntityID("read", in: report)])
    }

    func testUntypedArrowReadStillOrdersTheOnlyNewMemberBeforeItsUse() throws {
        let report = try analyzeMembers([
            (
                "a_use.ts", .typescript,
                "import {Panel} from './z_def'; export function read(panels: Panel[]) {}",
                """
                import {Panel} from './z_def';
                export function read(panels: Panel[]) { panels.forEach(entry => entry.launch()); }
                """
            ),
            ("z_def.ts", .typescript, "export class Panel {}", "export class Panel { launch() {} }")
        ])
        let filesOnly = RevisionFlowDeltaReport(base: report.base, target: report.target, files: report.files)
        let dependencies = FlowStackPlanner.plan(filesOnly).edges.flatMap(\.dependencies)

        XCTAssertEqual(dependencies.map(\.reason), [.member])
        XCTAssertEqual(dependencies.map(\.dependent), try [changedEntityID("read", in: report)])
    }
}
