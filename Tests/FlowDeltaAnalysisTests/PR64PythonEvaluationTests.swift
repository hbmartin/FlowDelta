@testable import FlowDeltaCore
import XCTest

final class PR64PythonEvaluationTests: XCTestCase {
    private let prelude = """
    from implementations import A as Alias, B
    def mutate():
        global Alias
        Alias = B
        return []
    """

    func testPossibleGlobalWritesRetainOriginalCallable() throws {
        for replacement in [
            """
            def replace(flag):
                global mutate
                if flag:
                    mutate = lambda: None
            replace(False)
            """,
            """
            from contextlib import contextmanager
            @contextmanager
            def replace(flag):
                yield
                global mutate
                if flag:
                    mutate = lambda: None
            with replace(False): pass
            """
        ] {
            XCTAssertNil(try receiver(after: replacement + "\nmutate()"))
            XCTAssertEqual(
                try receiver(after: replacement + "\nmutate = lambda: None\nmutate()"),
                .symbol(module: "implementations", member: "A")
            )
        }
    }

    func testComprehensionTargetsShadowCallsOnlyInsideTheImplicitScope() throws {
        let original = MemberReceiverBindings.PythonImportBinding.symbol(module: "implementations", member: "A")
        XCTAssertEqual(try receiver(after: "[mutate() for mutate in [lambda: None]]"), original)
        XCTAssertEqual(try receiver(after: "[[mutate() for inner in [0]] for mutate in [lambda: None]]"), original)
        XCTAssertNil(try receiver(after: "[mutate() for x in [0]]"))
        XCTAssertNil(try receiver(after: "[mutate() for mutate in mutate()]"))
    }

    func testOnlyOutermostIterableOfGeneratorExpressionRunsAtCreation() throws {
        let original = MemberReceiverBindings.PythonImportBinding.symbol(module: "implementations", member: "A")
        XCTAssertNil(try receiver(after: "pending = (x for x in mutate())"))
        XCTAssertEqual(try receiver(after: "pending = (mutate() for x in [0])"), original)
        XCTAssertEqual(try receiver(after: "pending = (y for x in [0] for y in mutate())"), original)
    }

    func testClassSuitesTrackEffectsWithTheirOwnSourceOrderAndBindings() throws {
        let original = MemberReceiverBindings.PythonImportBinding.symbol(module: "implementations", member: "A")
        for path in ["use.py", "pkg/__init__.py"] {
            XCTAssertNil(try receiver(after: "class Setup:\n    mutate()", path: path))
            XCTAssertNil(try receiver(after: "class Setup:\n    mutate()\n    mutate = lambda: None", path: path))
            XCTAssertEqual(
                try receiver(after: "class Setup:\n    mutate = lambda: None\n    mutate()", path: path),
                original
            )
            XCTAssertEqual(
                try receiver(
                    after: "if flag:\n    class Setup:\n        mutate = lambda: None\n        mutate()",
                    path: path
                ),
                original
            )
            XCTAssertNil(try receiver(after: "class Setup:\n    mutate = lambda: None\nmutate()", path: path))
            XCTAssertNil(try receiver(
                after: "class Setup:\n    mutate = lambda: None\n    del mutate\n    mutate()",
                path: path
            ))
        }
    }

    func testDefinitionTimeExpressionsApplyEffectsWithoutRunningFunctionBodies() throws {
        let original = MemberReceiverBindings.PythonImportBinding.symbol(module: "implementations", member: "A")
        XCTAssertNil(try receiver(after: "def f(value=mutate()): pass"))
        XCTAssertNil(try receiver(after: "f = lambda value=mutate(): value"))
        XCTAssertNil(try receiver(after: """
        def decorator():
            global Alias
            Alias = B
            return lambda f: f
        @decorator()
        def f(): pass
        """))
        XCTAssertNil(try receiver(after: """
        def base():
            global Alias
            Alias = B
            return object
        class Setup(base()): pass
        """))
        XCTAssertEqual(try receiver(after: "def f(): mutate()"), original)
        XCTAssertEqual(try receiver(after: "f = lambda: mutate()"), original)
    }

    func testModuleCallGraphUsesDefinitionEffects() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", prelude + """
            \n
            def configure(value=mutate()): pass

            def read():
                return Alias().hit()
            """),
            ("implementations.py", .python, "", """
            class A:
                def hit(self): return "a"
            class B:
                def hit(self): return "b"
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["read"], members: ["hit"]), ["read -> ?hit"])
    }

    private func receiver(after code: String, path: String = "use.py") throws -> MemberReceiverBindings
        .PythonImportBinding?
    {
        let source = SourceSnapshot(
            path: path,
            revision: .init("test"),
            language: .python,
            text: prelude + "\n" + code + "\n"
        )
        let facts = try XCTUnwrap(PythonPackageBindings(snapshot: source))
        return facts.receiverNamespace.binding("Alias", at: Int.max)?.pythonImport
    }
}
