import FlowDeltaCore
import XCTest

final class PR54PythonEffectsTests: XCTestCase {
    func testVariadicPositionalArgumentsReachTheUsedParameter() throws {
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


            def invoke(*callbacks, unused=None):
                return callbacks[1]()
            def run():
                global current
                current = A()
                invoke(None, swap)
                return current.hit()
            def control():
                global current
                current = A()
                invoke(None, lambda: None, unused=swap)
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["hit"]),
            ["control -> A.hit @ use.py", "run -> ?hit"]
        )
    }

    func testConditionalCalleesStillPublishPossibleWrites() throws {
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


            flag = True
            if flag:
                def change():
                    global current
                    current = B()
            else:
                def change():
                    global current
                    current = B()
            def run():
                global current
                current = A()
                change()
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testWalrusArgumentCannotChangeThePreviouslySelectedCallee() throws {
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


            def run():
                global current
                current = A()
                def change(*args):
                    global current
                    current = B()
                change((change := None))
                return current.hit()
            def control():
                global current
                current = A()
                swap(0)
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["hit"]),
            ["control -> ?hit", "run -> ?hit"]
        )
    }

    func testAnnotatedCoroutineBindingRetainsEffectsThroughAwait() throws {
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


            from typing import Coroutine
            async def deferred():
                global current
                current = B()
            async def run():
                global current
                current = A()
                pending: Coroutine = deferred()
                await pending
                return current.hit()
            async def control():
                global current
                current = A()
                pending = deferred()
                await pending
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["hit"]),
            ["control -> ?hit", "run -> ?hit"]
        )
    }

    func testUnmatchedKeywordsReachTheVariadicParameter() throws {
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


            def invoke(**kw):
                return kw['cb']()
            def run():
                global current
                current = A()
                invoke(cb=swap)
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testAwaitedImportedFactoryResultSurvivesAStoredCoroutine() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            class Item:
                def charge(self): return "Item"
            async def create() -> Item: return Item()
            """#),
            ("use.py", .python, "", #"""
            from lib import create
            from typing import Coroutine
            async def run():
                pending: Coroutine = create()
                alias = pending
                item = await alias
                return item.charge()
            async def control():
                item = await create()
                return item.charge()
            def before_await():
                pending = create()
                return pending.charge()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control", "before_await"], members: ["charge"]),
            ["before_await -> ?charge", "control -> Item.charge @ lib.py", "run -> Item.charge @ lib.py"]
        )
    }

    func testEagerComprehensionWritesEscapeWhileGeneratorBodyStaysLazy() throws {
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


            def run():
                global current
                current = A()
                [swap() for _ in [1]]
                return current.hit()
            def control():
                global current
                current = A()
                delayed = (swap() for _ in [1])
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["hit"]),
            ["control -> A.hit @ use.py", "run -> ?hit"]
        )
    }
}
