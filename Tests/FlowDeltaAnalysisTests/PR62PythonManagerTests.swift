@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR62PythonManagerTests: XCTestCase {
    func testManagerPhasesPreserveScopeAndAlternativeEffects() throws {
        let report = try analyzeMembers([
            ("managers.py", .python, "", Self.source)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: [
                    "async_walrus_read", "definition_read", "direct_read", "explicit_read", "implicit_class_read",
                    "implicit_read", "joined_read", "local_read", "nested", "walrus_read"
                ],
                members: ["hit"]
            ),
            [
                "async_walrus_read -> ?hit",
                "definition_read -> ?hit",
                "definition_read -> A.hit @ managers.py",
                "direct_read -> ?hit",
                "explicit_read -> ?hit",
                "implicit_class_read -> ?hit",
                "implicit_read -> ?hit",
                "joined_read -> ?hit",
                "local_read -> A.hit @ managers.py",
                "nested -> ?hit",
                "walrus_read -> ?hit"
            ]
        )
    }

    func testExitInvalidationProtectsNonlocalBindings() throws {
        let snapshot = SourceSnapshot(
            path: "managers.py", revision: .init("test"), language: .python, text: Self.source
        )
        let entities = try SourceAnalyzer().parse(snapshot, limits: .default).entities
        let nested = try XCTUnwrap(entities.first { $0.name == "nested" })
        let flow = PythonReceiverFlow(entity: nested, annotations: [])
        let local = PythonReceiverFlow.State.type(.init(type: "A"))
        let scope = nested.body.range.utf16Range
        let region = PythonReceiverFlow.Region(scope: scope, through: scope.upperBound)
        XCTAssertTrue(flow.globalWriteDelta(["shared"], in: region, state: ["shared": local]).isEmpty)
    }

    private static let source = """
    from contextlib import contextmanager, asynccontextmanager

    class A:
        def hit(self): return "A"
    class B:
        def hit(self): return "B"

    @contextmanager
    def walrus():
        global assigned
        yield (assigned := B())

    def walrus_read():
        global assigned
        assigned = A()
        with walrus():
            return assigned.hit()

    @asynccontextmanager
    async def async_walrus():
        global assigned
        yield (assigned := B())

    async def async_walrus_read():
        global assigned
        assigned = A()
        async with async_walrus():
            return assigned.hit()

    @contextmanager
    def definition():
        global replaced, untouched
        try:
            yield
        finally:
            def replaced():
                global untouched
                untouched = B()

    def definition_read():
        global replaced, untouched
        replaced = A()
        untouched = A()
        with definition():
            pass
        untouched.hit()
        return replaced.hit()

    shared = A()

    @contextmanager
    def cleanup():
        global shared
        yield
        shared = B()

    def implicit_read():
        with cleanup():
            pass
        return shared.hit()

    def local_read():
        shared = A()
        with cleanup():
            pass
        return shared.hit()

    def explicit_read():
        global shared
        shared = A()
        with cleanup():
            pass
        return shared.hit()

    @contextmanager
    def enter():
        global entry, exit
        entry = B()
        yield

    @contextmanager
    def leave():
        global entry, exit
        yield
        exit = B()

    def joined_read(flag):
        global entry, exit
        entry = A()
        exit = A()
        if flag:
            selected = enter
        else:
            selected = leave
        with selected():
            entry.hit()
        return exit.hit()

    def direct_read():
        global entry, exit
        entry = A()
        exit = A()
        with enter(), leave():
            entry.hit()
        return exit.hit()

    class Original:
        def hit(self): return "Original"

    @contextmanager
    def cleanup_class():
        global Original
        yield
        Original = B

    def implicit_class_read():
        with cleanup_class():
            pass
        return Original().hit()

    def enclosing():
        shared = A()
        def nested():
            nonlocal shared
            with cleanup():
                pass
            return shared.hit()
        return nested()
    """
}
