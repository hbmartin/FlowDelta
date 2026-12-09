import FlowDeltaCore
import XCTest

final class PR54DefinitionsTests: XCTestCase {
    func testClassBodyBindingOrderControlsTheLastMember() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            class Item:
                save = None
                def save(self): return 'method'
            class Shadowed:
                def save(self): return 'unused'
                save = None
            """#),
            ("use.py", .python, "", #"""
            from lib import Item, Shadowed
            def run(): return Item().save()
            def late(): return Shadowed().save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "late"], members: ["save"]),
            ["late -> ?save", "run -> Item.save @ lib.py"]
        )
    }

    func testMethodResultFollowsTheEffectiveClassBinding() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class Widget:
                def save(self): return "Widget"
            class Other:
                def save(self): return "Other"
            class Factory:
                def build(self) -> Widget: return Widget()
                build = None
            class OtherFactory:
                def build(self) -> Other: return Other()
            def make() -> Factory: return Factory()
            def make_other() -> OtherFactory: return OtherFactory()
            def run(): return make().build().save()
            def control(): return make_other().build().save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["build", "save"]),
            [
                "control -> Other.save @ use.py",
                "control -> OtherFactory.build @ use.py",
                "run -> ?build",
                "run -> ?save"
            ]
        )
    }

    func testNestedDefaultYieldMakesTheEnclosingFunctionAGenerator() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            class Item:
                def save(self): return "Item"
            def make() -> Item:
                def inner(value=(yield 1)): pass
                return Item()
            """#),
            ("use.py", .python, "", #"""
            from lib import make
            def run(): return make().save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["save"]),
            ["run -> ?save"]
        )
    }

    func testNestedDefaultCallsItsEnclosingParameter() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def hit(self): return 'A'
            class B:
                def hit(self): return 'B'
            current = None
            def swap(*args):
                global current
                current = B()


            def invoke(callback):
                def inner(value=callback()): pass
            def run():
                global current
                current = A()
                invoke(swap)
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testClassPatternCaptureShadowsAnInheritedMethod() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            class Base:
                def save(self): return "Base"
            class Product(Base):
                match 0:
                    case save: pass
            class Wild(Base):
                match 0:
                    case _: pass
            """#),
            ("use.py", .python, "", #"""
            from lib import Product, Wild
            def run(): return Product().save()
            def control(): return Wild().save()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["save"]),
            ["control -> Base.save @ lib.py", "run -> ?save"]
        )
    }

    func testBareInitializerImportDoesNotAdoptAnUnrelatedPackage() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", #"""
            def work(): return "package"
            """#),
            ("use.py", .python, "", #"""
            def run():
                from __init__ import work
                return work()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["work"]),
            ["run -> ?work"]
        )
    }

    func testBareInitializerImportSelectsTheTopLevelFile() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", #"""
            def work(): return "package"
            """#),
            ("__init__.py", .python, "", #"""
            def work(): return "root"
            """#),
            ("use.py", .python, "", #"""
            from __init__ import work
            def run(): return work()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["work"]),
            ["run -> work @ __init__.py"]
        )
    }

    func testNestedInitializerPackageTakesPrecedence() throws {
        let report = try analyzeMembers([
            ("pkg/__init__.py", .python, "", #"""
            def work(): return "package"
            """#),
            ("pkg/__init__/__init__.py", .python, "", #"""
            def work(): return "nested"
            """#),
            ("use.py", .python, "", #"""
            from pkg.__init__ import work
            def run(): return work()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["work"]),
            ["run -> work @ pkg/__init__/__init__.py"]
        )
    }
}
