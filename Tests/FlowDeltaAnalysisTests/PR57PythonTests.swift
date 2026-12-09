import FlowDeltaCore
import XCTest

final class PR57PythonTests: XCTestCase {
    func testNestedConsumerCapturesTheIteratorParameter() throws {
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


            def stream():
                global current
                current = B()
                yield 1
            def captured(values):
                def drain(): return list(values)
                if values is None: return None
                return drain()
            def captured_only(values):
                def drain(): return list(values)
                return drain()
            def shadowed(values):
                def drain(values): return list(values)
                if values is None: return None
                return drain([])
            def identity(values):
                return values is None
            def run():
                global current
                current = A()
                captured(stream())
                return current.hit()
            def only():
                global current
                current = A()
                captured_only(stream())
                return current.hit()
            def shadow():
                global current
                current = A()
                shadowed(stream())
                return current.hit()
            def control():
                global current
                current = A()
                identity(stream())
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "only", "shadow", "control"], members: ["hit"]),
            [
                "control -> A.hit @ use.py",
                "only -> ?hit",
                "run -> ?hit",
                "shadow -> A.hit @ use.py"
            ]
        )
    }

    func testNestedGeneratorFirstIterableDeterminesAsyncKind() throws {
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


            async def change():
                swap()
                return [1]
            async def change_direct():
                global current
                current = B()
                return [1]
            async def run():
                global current
                current = A()
                values = ((x for x in await change_direct()) for _ in [1])
                async for value in values:
                    pass
                return current.hit()
            async def lazy():
                global current
                current = A()
                values = ((x for x in await change_direct()) for _ in [1])
                return current.hit()
            async def direct():
                global current
                current = A()
                values = (await change_direct() for _ in [1])
                async for value in values:
                    pass
                return current.hit()
            async def inner_body():
                global current
                current = A()
                values = ((await change_direct() for x in [1]) for _ in [1])
                for value in values:
                    pass
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "lazy", "direct", "inner_body"], members: ["hit"]),
            [
                "direct -> ?hit",
                "inner_body -> A.hit @ use.py",
                "lazy -> A.hit @ use.py",
                "run -> ?hit"
            ]
        )
    }

    func testLaterClausesAndBodyReadTheEnclosingIterator() throws {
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
                values = (swap() for _ in [1])
                [v for _ in [1] for v in values]
                return current.hit()
            def first():
                global current
                current = A()
                values = (swap() for _ in [1])
                [v for v in values]
                return current.hit()
            def shadow():
                global current
                current = A()
                values = (swap() for _ in [1])
                [v for values in [[1]] for v in values]
                return current.hit()
            def callee():
                global current
                current = A()
                values = (swap() for _ in [1])
                [list(values) for _ in [1]]
                return current.hit()

            def unbound():
                global current
                current = A()
                values = (swap() for _ in [1])
                try:
                    [v for _ in [1] for v in values for values in [[1]]]
                except UnboundLocalError:
                    pass
                return current.hit()

            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "first", "shadow", "callee", "unbound"], members: ["hit"]),
            [
                "callee -> ?hit",
                "first -> ?hit",
                "run -> ?hit",
                "shadow -> A.hit @ use.py",
                "unbound -> A.hit @ use.py"
            ]
        )
    }
}
