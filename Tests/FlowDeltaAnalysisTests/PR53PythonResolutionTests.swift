import FlowDeltaCore
import XCTest

final class PR53PythonResolutionTests: XCTestCase {
    func testSubclassBindingBlocksAnInheritedMethod() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            class Base:
                def save(self): return "base"
            class Child(Base):
                save = None
            class Unshadowed(Base):
                pass
            """),
            ("use.py", .python, "", """
            from lib import Child, Unshadowed
            def run(): return Child().save()
            def valid(): return Unshadowed().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run", "valid"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> ?save",
                "valid -> Base.save @ lib.py"
            ]
        )
    }

    func testFromImportFollowsAReexportOfTheOuterClass() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", "from .impl import Outer"),
            ("pkg/impl.py", .python, "", """
            class Outer:
                class Inner:
                    def save(self): return "inner"
            """),
            ("use.py", .python, "", """
            from pkg import Outer
            import pkg as p
            def run(): return Outer.Inner().save()
            def qualified(): return p.Outer.Inner().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run", "qualified"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "qualified -> Outer.Inner.save @ pkg/impl.py",
                "run -> Outer.Inner.save @ pkg/impl.py"
            ]
        )
    }

    func testPythonFactoryUsesItsActualDescriptor() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            class Product:
                def save(self): return "product"
            class Factory:
                @staticmethod
                def static() -> Product: return Product()
                @classmethod
                def bound(owner) -> Product: return Product()
                @classmethod
                def old(cls) -> Product: return Product()
                def undecorated(cls) -> Product: return Product()
            """),
            ("use.py", .python, "", """
            from lib import Factory
            def run_static(): return Factory.static().save()
            def run_bound(): return Factory.bound().save()
            def run_old(): return Factory.old().save()
            def run_undecorated(): return Factory.undecorated().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run_static", "run_bound", "run_old", "run_undecorated"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run_bound -> Product.save @ lib.py",
                "run_old -> Product.save @ lib.py",
                "run_static -> Product.save @ lib.py",
                "run_undecorated -> ?save"
            ]
        )
    }

    func testExplicitPackageInitializerSpellingResolves() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", "def work(): return \"pkg\""),
            ("use.py", .python, "", """
            from pkg.__init__ import work
            def run(): return work()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["work"]
            ),
            [
                "run -> work @ pkg/__init__.py"
            ]
        )
    }

    func testOneQualifiedBaseProvidesInheritedMembers() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            class Base:
                def save(self): return "base"
            """),
            ("child.py", .python, "", """
            import lib as api
            class Child(api.Base): pass
            """),
            ("use.py", .python, "", """
            from child import Child
            def run(): return Child().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> Base.save @ lib.py"
            ]
        )
    }

    func testLexicalResultHintOnlyAppliesToABareCall() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class Wrong:
                def save(self): return "wrong"
            class Right:
                def save(self): return "right"
            class Builder:
                def create(self) -> Right: return Right()
            def run():
                def create() -> Wrong: return Wrong()
                return Builder().create().save()
            def bare():
                def create() -> Wrong: return Wrong()
                return create().save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run", "bare"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "bare -> Wrong.save @ use.py",
                "run -> Right.save @ use.py"
            ]
        )
    }

    func testGeneratorCreationLeavesGlobalsIntact() throws {
        let report = try analyzeMembers([
            ("remote.py", .python, "", """
            class Item:
                def charge(self): return "remote"
            """),
            ("use.py", .python, "", """
            import remote as ns
            def mutate():
                global ns
                ns = None
                yield 1
            def run():
                mutate()
                return ns.Item().charge()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> Item.charge @ remote.py"
            ]
        )
    }

    func testGeneratorIterationCanWriteGlobals() throws {
        let report = try analyzeMembers([
            ("remote.py", .python, "", """
            class Item:
                def charge(self): return "remote"
            """),
            ("use.py", .python, "", """
            import remote as ns
            def mutate():
                global ns
                ns = None
                yield 1
            def run():
                pending = mutate()
                for value in pending: pass
                return ns.Item().charge()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> ?charge"
            ]
        )
    }

    func testConditionalImportPreservesANonImportAlternative() throws {
        let report = try analyzeMembers([
            ("remote.py", .python, "", """
            class Item:
                def charge(self): return "remote"
            """),
            ("use.py", .python, "", """
            class NS:
                class Item:
                    def charge(self): return "local"
            alias = NS
            if False:
                import remote as alias
            def run():
                x = alias.Item()
                return x.charge()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> ?charge"
            ]
        )
    }

    func testAsyncAnnotationAppliesToTheAwaitedResult() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class Product:
                def close(self): return "product"
            def run():
                async def make() -> Product: return Product()
                job = make()
                return job.close()
            async def awaited():
                async def make() -> Product: return Product()
                job = await make()
                return job.close()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run", "awaited"],
                members: ["close"]
            ),
            [
                "awaited -> Product.close @ use.py",
                "run -> ?close"
            ]
        )
    }

    func testImportedAsyncFactoryNeedsAwait() throws {
        let report = try analyzeMembers([
            ("library.py", .python, "", """
            class Item:
                def charge(self): return "async"
            async def create() -> Item: return Item()
            """),
            ("use.py", .python, "", """
            from library import create
            def unawaited():
                pending = create()
                return pending.charge()
            async def awaited():
                pending = await create()
                return pending.charge()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["unawaited", "awaited"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "awaited -> Item.charge @ library.py",
                "unawaited -> ?charge"
            ]
        )
    }
}
