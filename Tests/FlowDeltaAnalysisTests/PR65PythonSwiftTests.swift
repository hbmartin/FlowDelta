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
