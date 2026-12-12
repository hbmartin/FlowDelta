@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR65PythonSwiftTests: XCTestCase {
    // MARK: - Python decorated generators

    func testUnknownDecoratorGeneratorKeepsCallbackArgumentEffects() throws {
        let report = try analyzeMembers([("use.py", .python, "", Self.classes + """
        def deco(fn):
            def wrapper(callback):
                callback()
                return fn(callback)
            return wrapper

        @deco
        def produce(callback):
            yield 1

        def plain(callback):
            yield 1

        def swap():
            global shared
            shared = B()

        def decorated_read():
            global shared
            shared = A()
            produce(swap)
            return shared.hit()

        def plain_read():
            global shared
            shared = A()
            plain(swap)
            return shared.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["decorated_read", "plain_read"], members: ["hit"]),
            ["decorated_read -> ?hit", "plain_read -> A.hit @ use.py"]
        )
    }

    // MARK: - Python joined managers

    func testJoinedManagersKeepEveryPhaseAndCallTimeWrites() throws {
        let report = try analyzeMembers([("managers.py", .python, "", Self.classes + """
        from contextlib import contextmanager

        def wrap(fn): return fn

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

        @wrap
        def risky():
            global entry
            entry = B()
            yield

        def conditional_read(flag):
            global entry, exit
            entry = A()
            exit = A()
            selected = enter if flag else leave
            with selected():
                entry.hit()
            return exit.hit()

        def mixed_read(flag):
            global entry, exit
            entry = A()
            exit = A()
            if flag:
                selected = risky
            else:
                selected = leave
            with selected():
                entry.hit()
            return exit.hit()

        def same_read(flag):
            global entry, exit
            entry = A()
            exit = A()
            selected = leave if flag else leave
            with selected():
                entry.hit()
            return exit.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["conditional_read", "mixed_read", "same_read"], members: ["hit"]),
            [
                "conditional_read -> ?hit",
                "mixed_read -> ?hit",
                "same_read -> ?hit",
                "same_read -> A.hit @ managers.py"
            ]
        )
    }

    func testFailedManagerEntryRunsItsCleanup() throws {
        let report = try analyzeMembers([("managers.py", .python, "", Self.classes + """
        from contextlib import contextmanager

        def risky(): pass

        @contextmanager
        def guarded():
            global shared
            try:
                risky()
                yield
            finally:
                shared = B()

        @contextmanager
        def plain():
            yield

        def guarded_read():
            global shared
            shared = A()
            try:
                with guarded():
                    while True:
                        pass
            except:
                return shared.hit()

        def plain_read():
            global shared
            shared = A()
            try:
                with plain():
                    while True:
                        pass
            except:
                return shared.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["guarded_read", "plain_read"], members: ["hit"]),
            ["guarded_read -> ?hit", "plain_read -> A.hit @ managers.py"]
        )
    }

    // MARK: - Python possible global rebinds

    func testPossibleGlobalRebindInsideFunctionKeepsTheOriginalCallable() throws {
        let report = try analyzeMembers([("use.py", .python, "", Self.classes + """
        current = A()

        def log():
            global state
            state = B()

        def maybe_swap(flag):
            global log
            if flag:
                log = lambda: None

        def maybe_replace(flag):
            global current
            if flag:
                current = B()

        def run(flag):
            global state
            state = A()
            maybe_swap(flag)
            log()
            return state.hit()

        def swap_only(flag):
            global state
            state = A()
            maybe_swap(flag)
            return state.hit()

        def replaced(flag):
            maybe_replace(flag)
            return current.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "swap_only", "replaced"], members: ["hit"]),
            ["replaced -> ?hit", "run -> ?hit", "swap_only -> A.hit @ use.py"]
        )
    }

    // MARK: - Python syntax recovery

    func testBrokenModuleStatementInvalidatesTheNamesItMayBind() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", """
            from implementations import Client, Intact

            class Client:
                def broken(self, :
                    pass
            """),
            ("implementations.py", .python, "", """
            class Client:
                def go(self): pass
            class Intact:
                def go(self): pass
            """),
            ("use.py", .python, "", """
            from models import Client, Intact

            def shadowed():
                Client().go()

            def intact():
                Intact().go()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["shadowed", "intact"], members: ["go"]),
            ["intact -> Intact.go @ implementations.py", "shadowed -> ?go"]
        )
    }

    func testBrokenModuleStatementInvalidatesImportedBindings() throws {
        let original = MemberReceiverBindings.PythonImportBinding.symbol(module: "implementations", member: "A")
        let broken = [
            "class Alias:\n    def broken(self, :\n        pass",
            "def Alias(:\n    pass",
            "Alias = make(",
            "Alias, other = (",
            "@decorate(\nclass Alias: pass",
            "if flag:\n    Alias = B\n    def broken(:\n        pass",
            "class Broken:\n    global Alias\n    def broken(self, :\n        pass"
        ]
        for code in broken {
            XCTAssertNil(try moduleReceiver("Alias", after: code), code)
            XCTAssertEqual(try moduleReceiver("Other", after: code), original, code)
        }
        // Intact names, and names a broken definition binds only in its own scope, keep their values.
        for code in [
            "def broken(:\n    pass",
            "def local(:\n    Alias = B",
            "class Broken:\n    def ok(self):\n        global Other\n        Alias = B\n"
                + "    def broken(self, :\n        pass"
        ] {
            XCTAssertEqual(try moduleReceiver("Alias", after: code), original, code)
        }
    }

    // MARK: - Swift typealias walk

    func testSwiftTypealiasWalkGrowsLinearlyWithFlatErrorChildren() throws {
        let ratio = try growth(from: 500) { literals in
            let text = Self.aliasFile(literals: literals)
            let root = try XCTUnwrap(MemberImports.swiftRoot(for: text))
            XCTAssertEqual(MemberImports.aliases(in: text, from: root).map(\.name), ["Actual"])
            return { _ = MemberImports.aliases(in: text, from: root) }
        }
        // About 16. Error recovery leaves the literals as direct children of one node, and when the walk indexed
        // each child from the first, about 280.
        XCTAssertLessThan(ratio, 50, "typealias walk over 16 times as many literals took \(ratio) times as long")
    }

    func testSwiftTypealiasWalkStopsAtTheSyntaxNodeLimit() throws {
        func declarations(_ count: Int) -> String {
            "typealias Actual = Swift.Int\n" + (0 ..< count).map { "let v\($0) = \($0)\n" }.joined()
                + "typealias Last = Swift.Int\n"
        }
        let text = declarations(1000)
        let root = try XCTUnwrap(MemberImports.swiftRoot(for: text))
        XCTAssertEqual(MemberImports.aliases(in: text, from: root).map(\.name), ["Actual", "Last"])
        XCTAssertEqual(MemberImports.aliases(in: text).map(\.name), ["Actual", "Last"])
        XCTAssertTrue(MemberImports.aliases(in: text, from: root, nodeLimit: 1000).isEmpty)
        // Each declaration is seven nodes, so this file is over the default limit, as are the files it skips.
        let large = declarations(AnalysisLimits.default.maximumSyntaxNodesPerFile / 5)
        XCTAssertTrue(MemberImports.aliases(in: large).isEmpty)
    }

    private func moduleReceiver(_ name: String, after code: String) throws -> MemberReceiverBindings
        .PythonImportBinding?
    {
        let source = SourceSnapshot(
            path: "use.py",
            revision: .init("test"),
            language: .python,
            text: "from implementations import A as Alias, B, A as Other\n" + code + "\n"
        )
        let facts = try XCTUnwrap(PythonPackageBindings(snapshot: source))
        return facts.receiverNamespace.binding(name, at: Int.max)?.pythonImport
    }

    private static let classes = """
    class A:
        def hit(self): return "A"
    class B:
        def hit(self): return "B"

    """

    private static func aliasFile(literals: Int) -> String {
        "typealias Actual = Swift.Int\n" + String(repeating: "\"a\" ", count: literals) + "\n"
    }
}
