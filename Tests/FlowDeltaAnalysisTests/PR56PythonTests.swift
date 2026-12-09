import FlowDeltaCore
import XCTest

final class PR56PythonTests: XCTestCase {
    func testGeneratorExpressionEffectsFollowConsumption() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def hit(self): return 'A'
            class B:
                def hit(self): return 'B'
            current = None

            def swap():
                global current
                current = B()
                return 1

            def consume(values):
                for value in values:
                    pass
            def ignore(values): pass
            def inspect_only(values): return values is not None

            def inline():
                global current
                current = A()
                consume(swap() for _ in [1])
                return current.hit()
            def parenthesized():
                global current
                current = A()
                consume((swap() for _ in [1]))
                return current.hit()
            def builtin():
                global current
                current = A()
                list(swap() for _ in [1])
                return current.hit()
            def advanced():
                global current
                current = A()
                values = (swap() for _ in [1])
                alias = values
                next(alias)
                return current.hit()
            def not_advanced():
                global current
                current = A()
                ignore(swap() for _ in [1])
                return current.hit()
            def only_inspected():
                global current
                current = A()
                inspect_only((swap() for _ in [1]))
                return current.hit()
            def loop():
                global current
                current = A()
                for value in (swap() for _ in [1]):
                    pass
                return current.hit()
            def unpacked():
                global current
                current = A()
                ignore(*(swap() for _ in [1]))
                return current.hit()
            def eager_comp():
                global current
                current = A()
                [value for value in (swap() for _ in [1])]
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: [
                    "advanced", "builtin", "eager_comp", "inline", "loop",
                    "not_advanced", "only_inspected", "parenthesized", "unpacked"
                ],
                members: ["hit"]
            ),
            [
                "advanced -> ?hit", "builtin -> ?hit", "eager_comp -> ?hit", "inline -> ?hit", "loop -> ?hit",
                "not_advanced -> A.hit @ use.py", "only_inspected -> A.hit @ use.py",
                "parenthesized -> ?hit", "unpacked -> ?hit"
            ]
        )
    }

    func testAsyncGeneratorExpressionsRetainTheirDeferredWrites() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def hit(self): return 'A'
            class B:
                def hit(self): return 'B'
            current = None

            async def swap():
                global current
                current = B()
                return 1

            async def consume(values):
                async for value in values:
                    pass

            async def deferred():
                global current
                current = A()
                coroutine = consume(await swap() for _ in [1])
                return current.hit()
            async def awaited():
                global current
                current = A()
                await consume(await swap() for _ in [1])
                return current.hit()
            async def loop(source):
                global current
                current = A()
                values = (await swap() async for _ in source)
                async for value in values:
                    pass
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["awaited", "deferred", "loop"], members: ["hit"]),
            ["awaited -> ?hit", "deferred -> A.hit @ use.py", "loop -> ?hit"]
        )
    }
}
