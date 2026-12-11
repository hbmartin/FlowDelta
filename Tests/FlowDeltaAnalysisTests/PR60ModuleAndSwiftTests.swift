@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR60ModuleAndSwiftTests: XCTestCase {
    // MARK: Script modules

    func testRootAliasWithoutSourceDirectorySearchesEachAncestor() throws {
        let library: MemberSource = ("lib/db.ts", .typescript, "", "export function query() {}")
        let page: MemberSource = ("app/dashboard/page.tsx", .typescript, "", """
        import { query } from '@/lib/db';
        export function Page() { query(); }
        """)
        let report = try analyzeMembers([library, page])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["Page"], members: ["query"]),
            ["Page -> query @ lib/db.ts"]
        )
        let decoy: MemberSource = ("app/dashboard/lib/db.ts", .typescript, "", "export function query() {}")
        let ambiguous = try analyzeMembers([library, decoy, page])
        XCTAssertEqual(try pr53Edges(ambiguous, callers: ["Page"], members: ["query"]), ["Page -> ?query"])
    }

    func testRequireMapsAnExplicitJavaScriptExtensionToItsTypeScriptSource() throws {
        let report = try analyzeMembers([
            ("foo.ts", .typescript, "", "export function run() {}"),
            ("use.js", .javascript, "", """
            const {run} = require('./foo.js');
            export function use() { run(); }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["use"], members: ["run"]), ["use -> run @ foo.ts"])

        let both = try analyzeMembers([
            ("foo.ts", .typescript, "", "export function run() {}"),
            ("foo.js", .javascript, "", "function run() {} module.exports = {run};"),
            ("use.js", .javascript, "", """
            const {run} = require('./foo.js');
            export function use() { run(); }
            """)
        ])
        XCTAssertEqual(try pr53Edges(both, callers: ["use"], members: ["run"]), ["use -> run @ foo.js"])
    }

    func testRequirePrefersTheFileStemBeforeItsIndex() throws {
        let report = try analyzeMembers([
            ("lib.ts", .typescript, "", "export function run() {}"),
            ("lib/index.js", .javascript, "", "function run() {} module.exports = {run};"),
            ("use.js", .javascript, "", """
            const {run} = require('./lib');
            export function use() { run(); }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["use"], members: ["run"]), ["use -> run @ lib.ts"])
    }

    func testRequireThroughARootAliasSearchesEachCandidatePath() throws {
        let library: MemberSource = ("lib/db.js", .javascript, "", "function run() {} module.exports = {run};")
        let user: MemberSource = ("app/dashboard/page.js", .javascript, "", """
        const {run} = require('@/lib/db');
        export function use() { run(); }
        """)
        let report = try analyzeMembers([library, user])
        XCTAssertEqual(try pr53Edges(report, callers: ["use"], members: ["run"]), ["use -> run @ lib/db.js"])
        let decoy: MemberSource = ("app/lib/db.ts", .typescript, "", "export function run() {}")
        let ambiguous = try analyzeMembers([library, decoy, user])
        XCTAssertEqual(try pr53Edges(ambiguous, callers: ["use"], members: ["run"]), ["use -> ?run"])
    }

    func testRootAliasCandidatesMatchFilesFromEveryAncestor() {
        let files = ["lib/db.ts", "app/lib/db.ts", "app/dashboard/lib/db/index.ts", "other/lib/db.ts"]
        XCTAssertEqual(
            files.filter {
                MemberImports.module("@/lib/db", importedBy: "app/dashboard/page.tsx", is: $0, family: .script)
            },
            ["lib/db.ts", "app/lib/db.ts", "app/dashboard/lib/db/index.ts"]
        )
        XCTAssertEqual(
            files.filter { MemberImports.module("@/lib/db", importedBy: "src/page.tsx", is: $0, family: .script) },
            []
        )
    }

    // MARK: Python names

    func testModuleFunctionShadowsAnImportedClassAtItsCallSites() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", """
            class Widget:
                def render(self): pass
            class Gadget:
                def render(self): pass
            """),
            ("use.py", .python, "", """
            from models import Widget

            def Widget(*args):
                return None

            def direct():
                Widget().render()

            def bound():
                w = Widget()
                w.render()
            """),
            ("annotated.py", .python, "", """
            from models import Widget, Gadget

            def Widget(*args) -> Gadget:
                return Gadget()

            def annotated():
                Widget().render()
            """),
            ("plain.py", .python, "", """
            from models import Widget

            def plain():
                Widget().render()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["direct", "bound", "annotated", "plain"], members: ["render"]),
            [
                "annotated -> Gadget.render @ models.py",
                "bound -> ?render",
                "direct -> ?render",
                "plain -> Widget.render @ models.py"
            ]
        )
    }

    func testMethodCallResultIgnoresAModuleCoroutineOfTheSameName() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class Product:
                def save(self): pass

            class Factory:
                def create(self) -> Product:
                    return Product()

            async def create():
                return None

            def use(obj: Factory):
                obj.create().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["use"], members: ["save"]),
            ["use -> Product.save @ use.py"]
        )
    }

    func testImportedClassMethodChainReadsTheMethodsAnnotatedResult() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", """
            def wrap(method):
                return method

            class Conn:
                def close(self): pass

            class Base:
                def lease(self) -> Conn:
                    return Conn()

            class Pool(Base):
                def acquire(self) -> Conn:
                    return Conn()

                async def fetch(self) -> Conn:
                    return Conn()

                @wrap
                def wrapped(self) -> Conn:
                    return Conn()
            """),
            ("use.py", .python, "", """
            from models import Pool

            def chained():
                Pool().acquire().close()

            def inherited():
                Pool().lease().close()

            def coroutine():
                Pool().fetch().close()

            def decorated():
                Pool().wrapped().close()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["chained", "inherited", "coroutine", "decorated"], members: ["close"]),
            [
                "chained -> Conn.close @ models.py",
                "coroutine -> ?close",
                "decorated -> ?close",
                "inherited -> Conn.close @ models.py"
            ]
        )
    }

    func testConditionalReimportAfterAPackageClassLeavesItUnknown() throws {
        func report(_ initializer: String) throws -> RevisionFlowDeltaReport {
            try analyzeMembers([
                ("pkg/__init__.py", .python, "", initializer),
                ("use.py", .python, "", """
                from pkg import Client

                def run():
                    Client().go()
                """)
            ])
        }
        let declaration = """
        class Client:
            def go(self): pass

        """
        XCTAssertEqual(
            try pr53Edges(report(declaration), callers: ["run"], members: ["go"]),
            ["run -> Client.go @ pkg/__init__.py"]
        )
        let speedups = try report(declaration + """
        try:
            from ._speedups import Client
        except ImportError:
            pass
        """)
        XCTAssertEqual(try pr53Edges(speedups, callers: ["run"], members: ["go"]), ["run -> ?go"])
        let rebound = try report(declaration + "Client = make_client()\n")
        XCTAssertEqual(try pr53Edges(rebound, callers: ["run"], members: ["go"]), ["run -> ?go"])
    }

    func testSwiftRecoversTypealiasAfterAURLStringInAFullFile() throws {
        let text = """
        struct Payload { static func charge() {} }
        let url = "https://example"; typealias URLReview = Payload
        /* typealias IgnoredBlock = Payload */ typealias BlockReview = Payload
        let string = "typealias IgnoredString = Payload"
        // typealias IgnoredLine = Payload
        func urlAlias() { URLReview.charge() }
        func blockAlias() { BlockReview.charge() }
        """
        let aliases = MemberImports.aliases(in: text)
        XCTAssertEqual(aliases.map(\.name), ["URLReview", "BlockReview"])
        XCTAssertEqual(aliases.map(\.target), ["Payload", "Payload"])

        let report = try analyzeMembers([("use.swift", .swift, "", text)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["blockAlias", "urlAlias"], members: ["charge"]),
            ["blockAlias -> Payload.charge @ use.swift", "urlAlias -> Payload.charge @ use.swift"]
        )
    }

    func testUnrelatedParseErrorKeepsTheClassFactsOfTheFile() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", """
            class Base:
                def save(self): pass

            class Child(Base):
                pass

            def broken(:
                pass
            """),
            ("use.py", .python, "", """
            from models import Child

            def run():
                Child().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["save"]),
            ["run -> Base.save @ models.py"]
        )
    }

    func testConditionalDefinitionOfABuiltinNameMayLeaveTheBuiltin() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            import sys

            if sys.platform == "win32":
                def open(path):
                    return path

            if sys.platform == "win32":
                def custom():
                    return 1

            def read():
                return open("data")

            def use_custom():
                return custom()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["read", "use_custom"], members: ["open", "custom"]),
            ["read -> ?open", "use_custom -> custom @ use.py"]
        )
    }

    func testInitializerImportFromAPackageScriptNamesItsOwnPackage() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", "def helper(): pass\n"),
            ("pkg/run.py", .python, "", """
            from __init__ import helper

            def main():
                helper()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["main"], members: ["helper"]),
            ["main -> helper @ pkg/__init__.py"]
        )
        XCTAssertTrue(MemberImports.module(
            "__init__",
            importedBy: "pkg/run.py",
            is: "pkg/__init__.py",
            family: .python
        ))
        XCTAssertTrue(MemberImports.module("__init__", importedBy: "run.py", is: "__init__.py", family: .python))
        XCTAssertFalse(MemberImports.module("__init__", importedBy: "run.py", is: "pkg/__init__.py", family: .python))
    }

    // MARK: Swift headers

    func testTypeAliasKeywordCountsOnlyAtADeclarationStart() {
        let text = #"""
        /// This typealias Review names the graph review.
        typealias Review = GraphReview
        // typealias Void = Payload
        let note = "x;typealias Fake = Other; y"
        /*
         * typealias Documented = Other
         */
        @available(*, deprecated) public typealias Old = New
        struct Box { typealias Inner = Int }
        let x = 1; typealias Semi = Int
        typealias Missing
        """#
        let aliases = MemberImports.aliases(in: text)
        XCTAssertEqual(aliases.map(\.name), ["Review", "Old", "Inner", "Semi"])
        XCTAssertEqual(aliases.map(\.target), ["GraphReview", "New", "Int", "Int"])
    }

    func testDocumentationMentioningTypeAliasKeepsTheAliasResolvable() throws {
        let report = try analyzeMembers([
            (
                "Support.swift", .swift,
                "enum GraphReview {\n    static func blank() -> Int { 0 }\n}\n",
                "enum GraphReview {\n    static func blank() -> Int { 0 }\n"
                    + "    static func shipping() -> Int { 1 }\n}\n"
            ),
            (
                "Tests.swift", .swift,
                "final class GraphTests {\n    /// This typealias Review names the graph review.\n"
                    + "    private typealias Review = GraphReview\n    func testA() {\n"
                    + "        use(Review.blank())\n    }\n}\n",
                "final class GraphTests {\n    /// This typealias Review names the graph review.\n"
                    + "    private typealias Review = GraphReview\n    func testA() {\n"
                    + "        use(Review.shipping())\n    }\n}\n"
            )
        ])
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("testA", in: report),
                definer: changedEntityID("shipping", in: report),
                member: "shipping"
            )]
        )
    }

    func testCommentedTypeAliasLeavesBuiltinVoid() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            struct Payload {}
            // typealias Void = Payload
            protocol P { func hit() }
            extension P { func hit() -> Void {} }
            func run(_ p: any P) { p.hit() }
            """#)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["hit"]), ["run -> P.hit @ use.swift"])
    }

    func testBacktickedTypeNamesMatchTheProtocolRequirement() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P {
                func hit(_ v: Int) -> Int
                func generic<T>(_ v: T) -> Int
            }
            extension P {
                func hit(_ v: `Int`) -> `Int` { 0 }
                func generic<U>(_ v: U) -> `Int` { 0 }
            }
            func run(_ p: any P) -> Int { p.hit(1) + p.generic(2) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit", "generic"]),
            ["run -> P.generic @ use.swift", "run -> P.hit @ use.swift"]
        )
    }

    // MARK: Performance

    func testLongSwiftStringDoesNotSupplyAliasDeclarations() {
        let fake = String(repeating: ";typealias Ignored ", count: 4000)
        let text = "let text = \"\(fake)\"\ntypealias Actual = Swift.Int"
        let aliases = MemberImports.aliases(in: text)
        XCTAssertEqual(aliases.map(\.name), ["Actual"])
        XCTAssertEqual(aliases.map(\.target), ["Swift.Int"])
    }

    func testSwiftContainerMembershipGrowsLinearlyWithExtensionMethods() throws {
        func index(methods: Int) throws -> (methods: [SourceEntity], index: MemberIndex) {
            var text = "protocol Shape {\n"
            for method in 0 ..< methods {
                text += "    func requirement\(method)()\n"
            }
            text += "}\n\nextension Shape {\n"
            for method in 0 ..< methods {
                text += "    func member\(method)() {}\n"
            }
            text += "}\n"
            let snapshot = SourceSnapshot(
                path: "Shape.swift", revision: RevisionIdentity("t"), language: .swift, text: text
            )
            let entities = try SourceAnalyzer().parse(snapshot, limits: AnalysisLimits()).entities
            let file = FileFlowDelta(
                comparison: FileComparison(old: nil, new: snapshot),
                entityChanges: entities.map { EntityChange(kind: .added, old: nil, new: $0, confidence: nil) },
                functionDeltas: []
            )
            return (entities.filter { $0.kind == .method }, MemberIndex(files: [file]))
        }
        let small = try index(methods: 4)
        XCTAssertEqual(
            small.methods.map { small.index.isSwiftProtocolRequirement($0, side: .target) },
            Array(repeating: true, count: 4) + Array(repeating: false, count: 4)
        )
        XCTAssertEqual(
            small.methods.map { small.index.isSwiftExtensionMember($0, side: .target) },
            Array(repeating: false, count: 4) + Array(repeating: true, count: 4)
        )

        let ratio = try growth(from: 20) { methods in
            let (entities, index) = try index(methods: methods)
            return {
                for entity in entities {
                    _ = index.isSwiftProtocolRequirement(entity, side: .target)
                    _ = index.isSwiftExtensionMember(entity, side: .target)
                }
            }
        }
        // About 16; when each lookup scanned every entity of the file, about 16 times that.
        XCTAssertLessThan(ratio, 50, "container lookups for 16 times as many methods took \(ratio) times as long")
    }
}
