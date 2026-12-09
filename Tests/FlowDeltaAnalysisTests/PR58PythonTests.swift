import FlowDeltaCore
import XCTest

final class PR58PythonTests: XCTestCase {
    func testComprehensionTargetsDoNotCaptureTheIteratorParameter() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class A:
                def hit(self): return 'A'
            class B:
                def hit(self): return 'B'

            def stream():
                global current
                current = B()
                yield 1

            def shadow(values):
                def drain():
                    return [[values for values in [1]] for values in [2] if values]
                return drain()

            def consume(values):
                def drain():
                    return [values for values in values]
                return drain()

            def shadowed():
                global current
                current = A()
                shadow(stream())
                return current.hit()

            def eager():
                global current
                current = A()
                consume(stream())
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["shadowed", "eager"], members: ["hit"]),
            ["eager -> ?hit", "shadowed -> A.hit @ use.py"]
        )
    }

    func testGeneratorUsesLiveBindingsAndItsOriginalFirstIterable() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class Before:
                def hit(self): return 'before'
            class After:
                def hit(self): return 'after'

            def mutate():
                global current
                current = After()

            def late():
                global current
                current = Before()
                pending = (mutate() for _ in [1])
                def mutate():
                    global current
                    current = After()
                current.hit()
                alias = pending
                list(alias)
                return current.hit()

            def rebound():
                global current
                current = Before()
                def effect():
                    global current
                    current = After()
                pending = (effect() for _ in [1])
                def effect(): return None
                list(pending)
                return current.hit()

            def first_iterable():
                global current
                current = Before()
                def values():
                    global current
                    current = After()
                    yield 1
                original = values()
                pending = (x for x in original)
                original = []
                list(pending)
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["first_iterable", "late", "rebound"], members: ["hit"]),
            ["first_iterable -> ?hit", "late -> ?hit", "late -> Before.hit @ use.py", "rebound -> Before.hit @ use.py"]
        )
    }

    func testDeferredIteratorEffectsSurviveJoinsAndEscape() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", #"""
            class Before:
                def hit(self): return 'before'
            class After:
                def hit(self): return 'after'

            def conditional(flag):
                global current
                current = Before()
                pending = (effect() for _ in [1])
                if flag:
                    def effect():
                        global current
                        current = After()
                else:
                    def effect(): return None
                for _ in pending:
                    pass
                return current.hit()

            async def asynchronous():
                global current
                current = Before()
                pending = (await effect() for _ in [1])
                async def effect():
                    global current
                    current = After()
                async for _ in pending:
                    pass
                return current.hit()

            def nested_late():
                global current
                current = Before()
                pending = (effect() for _ in [1])
                outer = (x for x in pending)
                def effect():
                    global current
                    current = After()
                list(outer)
                list(outer)
                return current.hit()

            def escaped(holder):
                global current
                current = Before()
                def mutate():
                    global current
                    current = After()
                pending = (effect() for _ in [1])
                holder.value = pending
                effect = mutate
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["asynchronous", "conditional", "escaped", "nested_late"],
                members: ["hit"]
            ),
            ["asynchronous -> ?hit", "conditional -> ?hit", "escaped -> ?hit", "nested_late -> ?hit"]
        )
    }
}
