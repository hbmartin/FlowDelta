import FlowDeltaCore
import XCTest

final class PR55PythonTests: XCTestCase {
    func testSoleGeneratorArgumentKeepsTheBodyLazy() throws {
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


            def ignore(values): pass
            def create_iterable():
                global current
                current = B()
                return [1]
            def run():
                global current
                current = A()
                ignore(swap() for _ in [1])
                return current.hit()
            def parenthesized():
                global current
                current = A()
                ignore((swap() for _ in [1]))
                return current.hit()
            def eager_iterator():
                global current
                current = A()
                ignore(0 for _ in create_iterable())
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "parenthesized", "eager_iterator"], members: ["hit"]),
            ["eager_iterator -> ?hit", "parenthesized -> A.hit @ use.py", "run -> A.hit @ use.py"]
        )
    }

    func testStarredArgumentRebindsBeforeKeywordCallback() throws {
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


            def invoke(*args, cb):
                return cb()
            def run():
                global current
                current = A()
                def cb():
                    global current
                    current = B()
                invoke(cb=cb, *((cb := lambda: None),))
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> A.hit @ use.py"]
        )
    }

    func testNestedComprehensionEvaluatesTheFirstIterableInTheEnclosingFrame() throws {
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


            def seed():
                global current
                current = B()
                return [1]
            def run():
                global current
                current = A()
                [[0 for _ in seed()] for _ in [1]]
                return current.hit()
            def generator_outermost():
                global current
                current = A()
                delayed = (0 for _ in seed())
                return current.hit()
            def relative_lazy():
                global current
                current = A()
                delayed = ([0 for _ in seed()] for _ in [1])
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "generator_outermost", "relative_lazy"], members: ["hit"]),
            ["generator_outermost -> ?hit", "relative_lazy -> A.hit @ use.py", "run -> ?hit"]
        )
    }

    func testConditionalCoroutinesPublishTheirWritesOnAwait() throws {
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
                async def change():
                    global current
                    current = B()
            else:
                async def change():
                    global current
                    current = B()
            async def run():
                global current
                current = A()
                pending = change()
                try:
                    return current.hit()
                finally:
                    pending.close()
            async def consumed():
                global current
                current = A()
                pending = change()
                await pending
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "consumed"], members: ["hit"]),
            ["consumed -> ?hit", "run -> A.hit @ use.py"]
        )
    }

    func testSharedAnnotationSurvivesJoiningDifferentConstructors() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            class Base:
                def hit(self): return "Base"
            class Left(Base): pass
            class Right(Base): pass
            """#),
            ("use.py", .python, "", #"""
            from lib import Base, Left, Right
            def run(flag):
                if flag:
                    item: Base = Left()
                else:
                    item: Base = Right()
                return item.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> Base.hit @ lib.py"]
        )
    }

    func testPropertySetterIsNotAReceiverMethod() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", #"""
            class Holder:
                @property
                def build(self):
                    return lambda: "callable from getter"
                @build.setter
                def build(self, value):
                    raise AssertionError("setter was not called")
            """#),
            ("use.py", .python, "", #"""
            from lib import Holder
            def run(): return Holder().build()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["build"]),
            ["run -> ?build"]
        )
    }

    func testManagerEvaluatesTheSubscriptTargetAfterEntry() throws {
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


            class Manager:
                def __enter__(self): return 0
                def __exit__(self, *args): return False
            def change():
                global current
                current = B()
                return 0
            def run(manager):
                global current
                current = A()
                slots = [None]
                with manager as slots[change()]:
                    return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testMixedExecutionKindsKeepTheirOwnWrites() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def eager(self): pass
                def late(self): pass
            class B:
                def eager(self): pass
                def late(self): pass
            first = A()
            second = A()
            async def noop(): pass
            if choose():
                def change():
                    global first
                    first = B()
                    return noop()
            else:
                async def change():
                    global second
                    second = B()
            async def before():
                global first, second
                first = A()
                second = A()
                pending = change()
                first.eager()
                second.late()
                pending.close()
            async def after():
                global first, second
                first = A()
                second = A()
                pending = change()
                await pending
                first.eager()
                second.late()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["before", "after"], members: ["eager", "late"]),
            ["after -> ?eager", "after -> ?late", "before -> ?eager", "before -> A.late @ use.py"]
        )
    }

    func testBranchJoinKeepsAwaitedWritesWithoutClaimingAnUnsharedResult() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def effect(self): pass
                def returned(self): pass
                def eager(self): pass
            class B:
                def effect(self): pass
                def returned(self): pass
                def eager(self): pass
            item = A()
            async def change() -> A:
                global item
                item = B()
                return A()
            async def other() -> B:
                return B()
            async def run(flag):
                global item
                item = A()
                if flag:
                    pending = change()
                else:
                    pending = other()
                item.eager()
                result = await pending
                item.effect()
                result.returned()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["eager", "effect", "returned"]),
            ["run -> ?effect", "run -> ?returned", "run -> A.eager @ use.py"]
        )
    }

    func testManagerMaySuppressFailureDuringTargetAssignment() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def hit(self): pass
            class B:
                def hit(self): pass
            class Manager:
                def __enter__(self): return 0
                def __exit__(self, *args): return True
            def run():
                value = A()
                alternative = B()
                slots = []
                with Manager() as slots[0]:
                    value = alternative
                return value.hit()
            def unpack():
                value = A()
                alternative = B()
                with Manager() as (first, second):
                    value = alternative
                return value.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "unpack"], members: ["hit"]),
            ["run -> ?hit", "unpack -> ?hit"]
        )
    }

    func testGeneratorWritesReachIterationAfterCreation() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def before(self): pass
                def after(self): pass
            class B:
                def before(self): pass
                def after(self): pass
            item = A()
            if choose():
                def change():
                    global item
                    item = B()
                    yield 1
            else:
                def change():
                    yield 2
            async def change_async():
                global item
                item = B()
                yield 1
            def run():
                global item
                item = A()
                pending = change()
                item.before()
                for value in pending:
                    pass
                item.after()
            async def run_async():
                global item
                item = A()
                pending = change_async()
                item.before()
                async for value in pending:
                    pass
                item.after()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "run_async"], members: ["after", "before"]),
            ["run -> ?after", "run -> A.before @ use.py", "run_async -> ?after", "run_async -> A.before @ use.py"]
        )
    }
}
