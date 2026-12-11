@testable import FlowDeltaCore
import XCTest

final class PR63PythonModuleTests: XCTestCase {
    private let module = """
    from contextlib import contextmanager
    from implementations import A as OnEnter, A as ViaWith, A as ViaCall, A as Restored, A as Unchanged, B

    @contextmanager
    def cleanup():
        global OnEnter, ViaWith, Restored
        OnEnter = B
        yield
        ViaWith = B
        Restored = B

    def mutate():
        global ViaCall
        ViaCall = B

    with cleanup() as ignored:
        inside = OnEnter
    after_with = ViaWith
    mutate()
    after_call = ViaCall
    from implementations import B as Restored

    def read_with():
        return ViaWith().hit()

    def read_direct():
        return ViaCall().hit()

    def read_restored():
        return Restored().hit()

    def unaffected():
        return Unchanged().hit()

    def local_shadow():
        ViaWith = B()
        with cleanup():
            pass
        return ViaWith.hit()

    def outer():
        ViaWith = B()
        def nonlocal_shadow():
            nonlocal ViaWith
            with cleanup():
                pass
            return ViaWith.hit()
        return nonlocal_shadow()
    """

    func testModuleManagerAndDirectCallInvalidateReceiverAliases() throws {
        let report = try analyzeMembers([
            ("main.py", .python, "", module),
            ("implementations.py", .python, "", """
            class A:
                def hit(self): return "a"
            class B:
                def hit(self): return "b"
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["read_with", "read_direct", "read_restored", "unaffected", "local_shadow"],
                members: ["hit"]
            ),
            [
                "local_shadow -> B.hit @ implementations.py",
                "read_direct -> ?hit",
                "read_restored -> B.hit @ implementations.py",
                "read_with -> ?hit",
                "unaffected -> A.hit @ implementations.py"
            ]
        )
    }

    func testModuleBindingsAreInvalidatedAtTheirExecutionSites() throws {
        let source = SourceSnapshot(path: "main.py", revision: .init("target"), language: .python, text: module)
        let facts = try XCTUnwrap(PythonPackageBindings(snapshot: source))
        let namespace = facts.receiverNamespace.inExecutionOrder(true)
        func at(_ marker: String) throws -> Int {
            let range = try XCTUnwrap(module.range(of: marker))
            return module[..<range.lowerBound].utf16.count
        }
        XCTAssertNotNil(try namespace.binding("OnEnter", at: at("with cleanup() as"))?.pythonImport)
        XCTAssertNil(try namespace.binding("OnEnter", at: at("inside ="))?.pythonImport)
        XCTAssertNotNil(try namespace.binding("ViaWith", at: at("inside ="))?.pythonImport)
        XCTAssertNil(try namespace.binding("ViaWith", at: at("after_with ="))?.pythonImport)
        XCTAssertNotNil(try namespace.binding("ViaCall", at: at("after_with ="))?.pythonImport)
        XCTAssertNil(try namespace.binding("ViaCall", at: at("after_call ="))?.pythonImport)
        XCTAssertNil(try namespace.binding("Restored", at: at("after_call ="))?.pythonImport)
        XCTAssertEqual(
            namespace.binding("Restored", at: Int.max)?.pythonImport,
            .symbol(module: "implementations", member: "B")
        )
        XCTAssertEqual(
            namespace.binding("Unchanged", at: Int.max)?.pythonImport,
            .symbol(module: "implementations", member: "A")
        )
    }
}
