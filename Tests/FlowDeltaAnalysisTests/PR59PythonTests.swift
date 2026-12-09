import FlowDeltaCore
import XCTest

final class PR59PythonTests: XCTestCase {
    func testGeneratorArgumentEscapesUnknownStorageButImmediateBuiltinUsesLiveBinding() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class Before:
                def hit(self): return "Before"

            class After:
                def hit(self): return "After"

            def mutate():
                global current
                current = After()

            def drain(items):
                list(items[0])

            def escaped():
                global current
                current = Before()
                items = []
                pending = (effect() for _ in [1])
                items.append(pending)
                effect = mutate
                drain(items)
                return current.hit()

            def immediate():
                global current
                current = Before()
                pending = (effect() for _ in [1])
                try:
                    list(pending)
                except NameError:
                    return current.hit()
                effect = mutate
                return current.hit()

            def rebound():
                global current
                current = Before()
                def effect():
                    global current
                    current = After()
                    return 1
                pending = (effect() for _ in [1])
                def effect(): return 0
                tuple(pending)
                sum(pending)
                return current.hit()

            def shadowed(list):
                global current
                current = Before()
                pending = (effect() for _ in [1])
                list(pending)
                effect = mutate
                return current.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["escaped", "immediate", "rebound", "shadowed"], members: ["hit"]),
            [
                "escaped -> ?hit",
                "immediate -> Before.hit @ use.py",
                "rebound -> Before.hit @ use.py",
                "shadowed -> ?hit"
            ]
        )
    }

    func testImportedAndWildcardBindingsCanShadowIterableBuiltins() throws {
        let report = try analyzeMembers([
            ("consumers.py", .python, "", """
            def list(value):
                saved.append(value)
            """),
            ("use.py", .python, "", """
            from consumers import list
            from extension import *

            class Before:
                def hit(self): pass
            class After:
                def hit(self): pass

            def mutate():
                global current
                current = After()

            def imported():
                global current
                current = Before()
                pending = (effect() for _ in [1])
                list(pending)
                effect = mutate
                return current.hit()

            def wildcard():
                global current
                current = Before()
                pending = (effect() for _ in [1])
                tuple(pending)
                effect = mutate
                return current.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["imported", "wildcard"], members: ["hit"]),
            ["imported -> ?hit", "wildcard -> ?hit"]
        )
    }
}
