import FlowDeltaCore
import XCTest

final class PR54PythonExitsTests: XCTestCase {
    func testExceptionJoinRetainsEntryValuesAndRestoresSiblingBranches() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class A:
                def hit(self): return "A"
            class B:
                def hit(self): return "B"

            def pending(): pass

            def mixed(flag):
                item = A()
                replacement = B()
                try:
                    if flag:
                        item = replacement
                        pending()
                    else:
                        pending()
                except Exception:
                    return item.hit()

            def after_write():
                item = A()
                replacement = B()
                try:
                    item = replacement
                    pending()
                    pending()
                except Exception:
                    return item.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["mixed", "after_write"], members: ["hit"]),
            ["after_write -> B.hit @ use.py", "mixed -> ?hit"]
        )
    }

    func testLexicalRebindingPreventsAnExactBuiltinExceptionMatch() throws {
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


            ValueError = TypeError
            def run():
                first = A()
                second = B()
                try:
                    raise ValueError()
                except TypeError:
                    value = second
                except ValueError:
                    value = first
                return value.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testContextManagerEntryAndExitCanReachTheHandler() throws {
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


            class Enter:
                def __enter__(self): raise ValueError()
                def __exit__(self, *args): return True
            class Exit:
                def __enter__(self): return self
                def __exit__(self, *args): raise ValueError()
            def run(manager):
                value = A()
                alternative = B()
                try:
                    with manager:
                        pass
                except ValueError:
                    value = alternative
                return value.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testFinallyReraisesTheIncomingException() throws {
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
                first = A()
                second = B()
                try:
                    try:
                        raise TypeError()
                    except TypeError:
                        try:
                            raise ValueError()
                        finally:
                            raise
                except TypeError:
                    value = first
                except ValueError:
                    value = second
                return value.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> B.hit @ use.py"]
        )
    }

    func testInvalidExceptionArgumentsThrowBeforeTheExplicitRaise() throws {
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
                first = A()
                second = B()
                try:
                    raise ValueError(unexpected=True)
                except TypeError:
                    value = second
                except ValueError:
                    value = first
                return value.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> B.hit @ use.py"]
        )
    }

    func testFinalizerWritesRespectCallerLocalOwnership() throws {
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
                current = A()
                try:
                    pass
                finally:
                    swap()
                return current.hit()
            def control():
                global current
                current = A()
                try:
                    pass
                finally:
                    swap()
                return current.hit()
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control"], members: ["hit"]),
            ["control -> ?hit", "run -> A.hit @ use.py"]
        )
    }
}
