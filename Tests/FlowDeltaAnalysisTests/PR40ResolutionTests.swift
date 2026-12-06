@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

final class PR40ResolutionTests: XCTestCase {
    func testUnknownAssignmentsAndJoinsKeepOnlyDeclaredTypeScriptHints() throws {
        let report = try analyzeMembers([("run.ts", .typescript, "", """
        class Panel { draw() {} }
        class Other extends Panel { draw() {} }
        declare function refresh(): Panel;
        function parameter(value: Panel, replacement: Panel) { value = replacement; value.draw(); }
        function local() { let value: Panel = new Panel(); value = refresh(); value.draw(); }
        function inferred() { let value: Panel = new Panel(); value = new Other(); value.draw(); }
        function joined(flag: boolean, value: Panel) { if (flag) value = new Other(); value.draw(); }
        function loop(value: Panel, values: Panel[]) {
            value = new Other();
            for (value of values) value.draw();
            value.draw();
        }
        function untyped() { let value = new Panel(); value = refresh(); value.draw(); }
        function erased() { let value: any = new Panel(); value = refresh(); value.draw(); }
        """)])
        let edges = callEdges(
            in: report,
            from: ["parameter", "local", "inferred", "joined", "loop", "untyped", "erased"]
        )
        .filter { $0.contains("draw ") }
        XCTAssertEqual(edges, [
            "erased -> ?draw - added",
            "inferred -> Other.draw receiver added",
            "joined -> Panel.draw receiver added",
            "local -> Panel.draw receiver added",
            "loop -> Panel.draw receiver added",
            "parameter -> Panel.draw receiver added",
            "untyped -> ?draw - added"
        ])
        let parameter = try changedEntityID("parameter", in: report)
        XCTAssertTrue(MemberReferences.references(in: report.files)
            .contains { $0.user == parameter && $0.member == "draw" })
    }

    func testFinallyReceivesJoinedStateAndWritesThroughToTheNextStatement() throws {
        let report = try analyzeMembers([("run.js", .javascript, "", """
        class Panel { before() {} after() {} }
        class Other { before() {} after() {} }
        function recover() {
            let value = new Panel();
            try { value = new Other(); } catch { value = new Other(); } finally {
                value.before();
                value = new Panel();
            }
            value.after();
        }
        function conditional(flag) {
            let value = new Panel();
            try { value = new Other(); } finally { if (flag) value = new Panel(); }
            value.after();
        }
        """)])
        let edges = callEdges(in: report, from: ["recover", "conditional"])
        XCTAssertTrue(edges.contains("recover -> ?before - added"))
        XCTAssertTrue(edges.contains("recover -> Panel.after receiver added"))
        XCTAssertTrue(edges.contains("conditional -> ?after - added"))
        let recovering = try changedEntityID("recover", in: report)
        let refs = MemberReferences.references(in: report.files).filter { $0.user == recovering }
        XCTAssertEqual(refs.map(\.member), ["after"])
    }

    func testLocalClassesResolveTheirOwnMethodsAndRespectLexicalShadowing() throws {
        let javascript = ("run.js", SourceLanguage.javascript, "", """
        class Panel { draw() {} }
        function first() {
            class Panel { draw() {} static ready() {} }
            const value = new Panel();
            value.draw();
            Panel.ready();
            { const Panel = factory(); const hidden = new Panel(); hidden.draw(); }
        }
        function second() {
            class Panel { draw() {} }
            const value = new Panel();
            value.draw();
        }
        function global() { const value = new Panel(); value.draw(); }
        """)
        let typescript = ("typed.ts", SourceLanguage.typescript, "", """
        function typed() {
            class Pane { release() {} }
            const value: Pane = new Pane();
            value.release();
        }
        """)
        let report = try analyzeMembers([javascript, typescript])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var drawingLines: [String: Int] = [:]
        for edge in graph.edges where edge.resolution == .receiver {
            let caller = try XCTUnwrap(nodes[edge.caller])
            let callee = try XCTUnwrap(nodes[edge.callee])
            if callee.name == "Panel.draw()" {
                drawingLines[caller.name] = callee.range?.start.line
            }
        }
        XCTAssertEqual(drawingLines, ["global()": 0, "first()": 2, "second()": 9])
        XCTAssertEqual(callEdges(in: report, from: ["typed"]).filter { $0.contains("release ") }, [
            "typed -> Pane.release receiver added"
        ])
        XCTAssertTrue(callEdges(in: report, from: ["first"]).contains("first -> ?draw - added"))
        XCTAssertTrue(callEdges(in: report, from: ["first"]).contains("first -> Panel.ready receiver added"))
        let user = try changedEntityID("first", in: report)
        let localMethod = try XCTUnwrap(report.entityChanges.compactMap(\.new).first {
            $0.qualifiedName == "Panel.draw()" && $0.range.start.line == 2
        })
        let references = MemberReferences.references(in: report.files).filter { $0.user == user && $0.member == "draw" }
        XCTAssertEqual(references.map(\.definer), [localMethod.id])
    }

    func testUnchangedLocalClassReadsCancelWhenTheirOffsetsMove() throws {
        let report = try analyzeMembers([("run.ts", .typescript, """
        function run() {
            class Panel { draw() {} }
            const value = new Panel();
            value.draw();
        }
        """, """
        function run() {
            const unused = 1;
            class Panel { draw() { return 1; } }
            const value = new Panel();
            value.draw();
        }
        """)])
        XCTAssertFalse(MemberRevision(files: report.files).uses.contains { $0.member == "draw" })
        XCTAssertTrue(callEdges(in: report, from: ["run"]).contains("run -> Panel.draw receiver retained"))
    }

    func testDecoratorTokensDoNotTurnAnInstanceMethodIntoAStaticMethod() throws {
        let report = try analyzeMembers([("run.js", .javascript, "", """
        class Worker { @decorators.static ping() {} static real() {} }
        class App {
            worker = new Worker();
            visit() { this.worker.ping(); this.worker.real(); }
        }
        """)])
        XCTAssertTrue(callEdges(in: report, from: ["App.visit"]).contains("App.visit -> Worker.ping receiver added"))
        XCTAssertTrue(callEdges(in: report, from: ["App.visit"]).contains("App.visit -> ?real - added"))
        let revision = MemberRevision(files: report.files)
        XCTAssertEqual(revision.definitions["ping"]?.first?.isTypeLevel, false)
        XCTAssertEqual(revision.definitions["real"]?.first?.isTypeLevel, true)
        let user = try changedEntityID("visit", in: "App", of: report)
        XCTAssertEqual(
            MemberReferences.references(in: report.files).filter { $0.user == user }.map(\.member).sorted(),
            [
                "ping", "worker"
            ]
        )

        let original = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "ping" })
        let encoded = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(SourceEntity.self, from: encoded).scriptIsStatic, false)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy["scriptIsStatic"] = nil
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertNil(try JSONDecoder().decode(SourceEntity.self, from: legacyData).scriptIsStatic)
    }

    func testTypeOnlyImportsCoexistWithSameNameValues() throws {
        let report = try analyzeMembers([
            ("types.ts", .typescript, "", """
            export interface Shape { paint(): void; }
            export function activate() {}
            """),
            ("use.ts", .typescript, "", """
            import type { Shape as P } from './types';
            import { type Shape as Q, activate } from './types';
            const P = 1;
            const Q = 2;
            function use(p: P, q: Q) { p.paint(); q.paint(); activate(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["use"]), [
            "use -> Shape.paint receiver added", "use -> activate direct added"
        ])
        let user = try changedEntityID("use", in: report)
        XCTAssertEqual(
            MemberReferences.references(in: report.files).filter { $0.user == user }.map(\.member),
            ["paint"]
        )
    }

    func testWrappedCommonJSSelfAssignmentPreservesAttachedAndDetachedAliases() throws {
        let report = try analyzeMembers([
            ("attached.js", .javascript, "", """
            function run() {}
            const unused = (exports = exports);
            exports.run = run;
            """),
            ("detached.js", .javascript, "", """
            function run() {}
            function root() {}
            module.exports = root;
            if (flag) exports = exports;
            exports.run = run;
            """),
            ("compound.js", .javascript, "", """
            function run() {}
            exports += exports;
            exports.run = run;
            """),
            ("use.js", .javascript, "", """
            const a = require('./attached').run;
            const b = require('./detached').run;
            const c = require('./compound').run;
            function attached() { a(); }
            function detached() { b(); }
            function compound() { c(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["attached", "detached", "compound"]), [
            "attached -> run direct added", "compound -> ?c - added", "detached -> ?b - added"
        ])
    }

    func testOwnedAndSupplementalBarrelsPreferAnExplicitImportedAliasOverAStar() throws {
        let right = ("impl.ts", SourceLanguage.typescript, "", "export class Actual { paint() {} }")
        let wrong = ("wrong.ts", SourceLanguage.typescript, "", "export class Public { paint() {} }")
        let barrel = ("barrel.ts", SourceLanguage.typescript, "", """
        import { Actual as Imported } from './impl';
        export { Imported as Public };
        export * from './wrong';
        """)
        let use = ("use.ts", SourceLanguage.typescript, "", """
        import { Public } from './barrel';
        function use(value: Public) { value.paint(); }
        """)
        let owned = try analyzeMembers([right, wrong, barrel, use])
        let target = RevisionIdentity("target")
        let surface = MemberImports.scriptExportSurface(in: barrel.3, language: .typescript, path: barrel.0)
        let snapshots = [right, wrong, use].map { source in
            let snapshot = SourceSnapshot(path: source.0, revision: target, language: .typescript, text: source.3)
            return FileComparison(old: nil, new: source.0 == "use.ts" ? snapshot.with(
                scriptModuleReexports: ["barrel.ts": surface.reexports],
                scriptModuleExplicitExports: ["barrel.ts": surface.localNames.sorted()],
                scriptModuleLocalExports: ["barrel.ts": surface.localExports]
            ) : snapshot)
        }
        let supplemental = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: RevisionIdentity("base"), target: target, files: snapshots
        ))
        for report in [owned, supplemental] {
            XCTAssertEqual(callEdges(in: report, from: ["use"]), ["use -> Actual.paint receiver added"])
        }
    }

    func testHeldDeclarationWithoutSnapshotUsesLocalExportMetadata() throws {
        let report = try analyzeMembers([
            ("decl.ts", .typescript, "", "export class Def { paint() {} }"),
            ("use.ts", .typescript, "", "import { Pub } from './bridge'; function use(value: Pub) { value.paint(); }")
        ])
        let held = try XCTUnwrap(report.files.first { $0.path == "decl.ts" })
        let importer = try XCTUnwrap(report.files.first { $0.path == "use.ts" })
        let snapshot = try XCTUnwrap(importer.comparison.new)
        for legacy in [true, false] {
            let attached = snapshot.with(
                scriptModuleReexports: ["bridge.ts": [
                    MemberModuleImport(module: "./decl", names: ["Pub": legacy ? "Def" : "Public"])
                ]],
                scriptModuleExplicitExports: ["decl.ts": [legacy ? "Def" : "Public"]],
                scriptModuleLocalExports: legacy ? nil : ["decl.ts": ["Public": "Def"]]
            )
            let aggregate = FileFlowDelta(
                comparison: FileComparison(old: nil, new: attached),
                entityChanges: held.entityChanges + importer.entityChanges,
                functionDeltas: []
            )
            XCTAssertEqual(
                callEdges(in: CallGraphBuilder().build(files: [aggregate])),
                ["use -> Def.paint receiver added"]
            )
            XCTAssertEqual(MemberReferences.references(in: [aggregate]).map(\.member), ["paint"])
        }
    }
}
