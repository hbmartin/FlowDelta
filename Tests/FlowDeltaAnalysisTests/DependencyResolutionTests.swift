import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class DependencyResolutionTests: XCTestCase {
    func testAnAmbientAugmentationIgnoresBracesInCommentsAndEscapedStrings() throws {
        let header = #"""
        export {};
        declare global {
          /* } this brace is not the end of the augmentation */
          const marker: "a \"quote\" and a }";
          // } neither is this one
        """#
        let report = try analyzeMembers([
            (
                "globals.d.ts", .typescript,
                header + "\n  interface Surface { height: number }\n}\n",
                header + "\n  interface Surface { height: number; width: number }\n}\n"
            ),
            (
                "draw.ts", .typescript,
                "export function draw(surface: Surface) { return surface.height; }",
                "export function draw(surface: Surface) { return surface.width; }"
            )
        ])

        XCTAssertEqual(MemberReferences.references(in: report.files), try [
            MemberReference(
                user: changedEntityID("draw", in: report),
                definer: changedEntityID("Surface", in: report),
                member: "width"
            )
        ])
    }

    func testAnUnfinishedAugmentationAndAnOversizedImportDoNotHideLaterFacts() {
        let text = """
        const example = "declare global";
        declare global {
          interface Visible {}
        }
        declare global {
          interface Unfinished {}
        """
        let ranges = MemberImports.scriptModuleFacts(in: text, language: .typescript, path: "entry.ts")?
            .globalRanges ?? []
        let buffer = Array(text.utf16)
        XCTAssertEqual(ranges.map { String(decoding: buffer[$0], as: UTF16.self) }, [
            "{\n  interface Visible {}\n}"
        ])

        let longComment = String(repeating: "x", count: 4100)
        let imports = """
        import { Missing /*\(longComment)*/ } from './missing';
        import { Found } from './found';
        """
        XCTAssertEqual(MemberImports.moduleImports(in: imports, language: .typescript), [
            MemberModuleImport(module: "./found", names: ["Found": "Found"])
        ])
    }

    func testImportedTypedReceiverWinsOverItsNameAndSwiftLabelsDoNotBind() throws {
        let report = try analyzeMembers([
            ("Sources/Kit/Types.swift", .swift, "", """
            struct Network { func refresh() {} }
            """),
            ("Sources/App/Entry.swift", .swift, "", """
            import Kit // Intermodule calls
            struct Cache { func refresh() {} }
            func process(of value: Int) {}
            func launch(cache: Network, process value: Int) {
                cache.refresh()
                process(of: value)
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["launch"]), [
            "launch -> Network.refresh receiver added",
            "launch -> process direct added"
        ])
    }

    func testFactoriesAndAliasesAreResolvedOnEachSide() throws {
        let declarations = """
        struct Alpha { func refresh() {} }
        struct Beta { func refresh() {} }
        func use() { make().refresh(); Choice().refresh() }
        """
        let report = try analyzeMembers([(
            "a.swift", .swift,
            declarations + "\nfunc make() -> Alpha { Alpha() }\ntypealias Choice = Alpha",
            declarations + "\nfunc make() -> Beta { Beta() }\ntypealias Choice = Beta"
        )])

        let edges = callEdges(in: report, from: ["use"])
        XCTAssertTrue(edges.contains("use -> Alpha.refresh receiver removed"), "\(edges)")
        XCTAssertTrue(edges.contains("use -> Beta.refresh receiver added"), "\(edges)")
    }

    func testScriptNamespacesDefaultExportsAndImportTriviaResolveDistinctCalls() throws {
        let report = try analyzeMembers([
            ("module.ts", .typescript, "", """
            export default function actual() {}
            export function misleading() {}
            export function refresh() {}
            """),
            ("app.ts", .typescript, "", """
            import misleading, * as tools from './module';
            import { /* a comment with 'wrong' */ refresh as run } from './module';
            function start() { misleading(); tools.refresh(); run(); }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["start"]), [
            "start -> actual direct added",
            "start -> refresh direct added"
        ])
    }

    func testAQualifiedScriptTypeDoesNotReadTheOtherNamespacesTypeOfTheSameName() throws {
        let header = "import * as One from './one';\nimport * as Two from './two';\n"
        let report = try analyzeMembers([
            ("one.ts", .typescript, "export class Props {}", "export class Props { static width = 1 }"),
            ("two.ts", .typescript, "export class Props {}", "export class Props { static width = 2 }"),
            (
                "reader.ts",
                .typescript,
                header + "function read() { return 0; }",
                header + "function read() { return One.Props.width; }"
            )
        ])
        let one = try XCTUnwrap(report.entityChanges.first { $0.new?.path == "one.ts" }?.entityID)
        let references = MemberReferences.references(in: report.files)
        XCTAssertEqual(references.map(\.definer), [one])
    }

    func testLocalPythonImportCannotReplaceAnotherFunctionsImport() throws {
        let report = try analyzeMembers([
            ("alpha.py", .python, "", "def local_choice():\n    pass"),
            ("beta.py", .python, "", "def remote_choice():\n    pass"),
            ("other/util.py", .python, "", "def help():\n    pass"),
            ("driver.py", .python, "", """
            import app.util as util
            from alpha import local_choice as choose
            def outside():
                choose()
                util.help()
            def inside():
                from beta import remote_choice as choose
                choose()
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["inside", "outside"]), [
            "inside -> remote_choice direct added",
            "outside -> ?help - added",
            "outside -> local_choice direct added"
        ])
    }

    func testGoRequiresCompletePackagePathBeforeLinking() throws {
        let report = try analyzeMembers([
            ("util/a.go", .go, "", "package util\nfunc Help() {}"),
            ("driver/a.go", .go, "", """
            package driver
            import util "other.example/util"
            func Run() { util.Help() }
            """)
        ], goPackages: ["util/a.go": "local.example/util"])

        XCTAssertEqual(callEdges(in: report, from: ["Run"]), ["Run -> ?Help - added"])
    }

    func testGoExportedBindingUsesItsActualDeclaredOrInferredType() throws {
        for binding in ["var Active Panel", "var Active = Panel{Height: 1}"] {
            let prefix = "package sample\n"
            let report = try analyzeMembers([
                (
                    "read.go",
                    .go,
                    prefix + "func read() int { return 0 }",
                    prefix + "func read() int { return Active.DepthMillimeters }"
                ),
                (
                    "panel.go",
                    .go,
                    prefix + "type Panel struct { Height int }; " + binding,
                    prefix + "type Panel struct { Height int; DepthMillimeters int }; " + binding
                )
            ])

            let plan = FlowStackPlanner.plan(report.with(concerns: nil))
            XCTAssertEqual(plan.slices.first?.members.first?.qualifiedName, "Panel", binding)
            XCTAssertEqual(plan.edges.first?.strength, .required, binding)
        }
    }

    func testAQualifiedTypeAndShorthandOptionalBindingReadTheMember() throws {
        let outer = """
        struct FeatureA {
            struct State {}
        }
        struct FeatureB {
            struct State {}
        }
        """
        let changed = outer.replacingOccurrences(of: "struct State {}", with: "struct State { static var ready = 1 }")
        let report = try analyzeMembers([
            ("Types.swift", .swift, outer, changed),
            ("Reader.swift", .swift, "func read() -> Int { 0 }", "func read() -> Int { FeatureA.State.ready }"),
            ("Frame.swift", .swift, "struct Frame {}", "struct Frame { var depth: Int? }"),
            (
                "Extension.swift",
                .swift,
                "extension Frame { func inspect() {} }",
                "extension Frame { func inspect() { if let depth { print(depth) } } }"
            )
        ])

        let links = MemberReferences.references(in: report.files)
        XCTAssertTrue(try links.contains(MemberReference(
            user: changedEntityID("read", in: report),
            definer: changedEntityID("State", in: "FeatureA", of: report),
            member: "ready"
        )), "\(links)")
        XCTAssertTrue(try links.contains(MemberReference(
            user: changedEntityID("inspect", in: report),
            definer: XCTUnwrap(report.entityChanges.first { $0.new?.path == "Frame.swift" }?.entityID),
            member: "depth"
        )), "\(links)")
    }

    func testBarrelAliasAmbientTypeAndSatisfiesValueKeepMemberLinks() throws {
        let oldReader = """
        import { Exposed as P } from './api';
        function read(props: P, surface: Surface) { return 0; }
        """
        let newReader = """
        import { Exposed as P } from './api';
        function read(props: P, surface: Surface) {
            props.title = 'new';
            const { width } = surface satisfies { height: number };
            return width;
        }
        """
        let barrel = "export { Props as Exposed } from '../props';"
        let report = try analyzeMembers([
            ("props.ts", .typescript, "export interface Props {}", "export interface Props { title: string }"),
            ("api/index.ts", .typescript, barrel, barrel),
            (
                "globals.d.ts",
                .typescript,
                "interface Surface { height: number }",
                "interface Surface { height: number; width: number }"
            ),
            ("reader.ts", .typescript, oldReader, newReader)
        ])

        let links = MemberReferences.references(in: report.files)
        XCTAssertEqual(Set(links.map(\.member)), ["title", "width"])
    }

    func testMemberRemovedDuringARenameUsesBaseModuleAndOrdersTheReaderFirst() throws {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(
                    path: "src/Props.ts",
                    revision: base,
                    language: .typescript,
                    text: "export interface Props { title: string; height: number }"
                ),
                new: SourceSnapshot(
                    path: "src/Model.ts",
                    revision: target,
                    language: .typescript,
                    text: "export interface Props { height: number }"
                )
            ),
            FileComparison(
                old: SourceSnapshot(
                    path: "src/Reader.ts",
                    revision: base,
                    language: .typescript,
                    text: "import { Props } from './Props';\nfunction read(p: Props) { return p.title; }"
                ),
                new: SourceSnapshot(
                    path: "src/Reader.ts",
                    revision: target,
                    language: .typescript,
                    text: "import { Props } from './Model';\nfunction read(p: Props) { return p.height; }"
                )
            )
        ]))
        let links = MemberReferences.references(in: report.files)
        XCTAssertEqual(links, try [MemberReference(
            user: changedEntityID("read", in: report),
            definer: changedEntityID("Props", in: report),
            member: "title",
            isRemoval: true
        )])
        XCTAssertEqual(FlowStackPlanner.plan(report.with(concerns: nil)).edges.first?.strength, .required)
    }

    func testMovingABodyOnlyMemberReaderDoesNotCreateAPreferredDependency() throws {
        let report = try analyzeMembers([
            ("Type.swift", .swift, "struct Frame { var depth = 0 }", "struct Frame { var depth = 4 }"),
            (
                "Read.swift",
                .swift,
                "func read(frame: Frame) -> Int { 0 }",
                "func read(frame: Frame) -> Int { frame.depth }"
            ),
            ("Other.swift", .swift, "func marker() -> Int { 0 }", "func marker() -> Int { 5 }")
        ])
        let user = try changedEntityID("read", in: report)
        let definer = try changedEntityID("Frame", in: report)
        let marker = try changedEntityID("marker", in: report)
        var editor = FlowConcernEditing(report: report)
        let source = try XCTUnwrap(editor.concerns.first { $0.memberIDs.contains(user) })
        XCTAssertTrue(source.memberIDs.contains(definer))
        XCTAssertTrue(source.links.contains { $0.from == user && $0.to == definer && $0.isMemberReference == true })
        let destination = try XCTUnwrap(editor.concerns.first { $0.memberIDs.contains(marker) })

        try editor.move(member: user, to: destination.id)

        XCTAssertTrue(FlowStackPlanner.plan(editor.report).edges.isEmpty)
    }
}
