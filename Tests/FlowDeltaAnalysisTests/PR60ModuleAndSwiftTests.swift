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
}
