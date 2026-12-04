@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// The call graph's walks over a callable's body keep their own stack, so a body nested thousands of levels deep
/// cannot overflow the thread that a synchronous `analyze` runs on, which may have a stack of only 512 KB.
final class CallGraphDeepNestingTests: XCTestCase {
    func testCallSitesOfADeeplyNestedBodyFitASmallStackInSourceOrder() throws {
        let body = DeepNesting.nestedCalls()

        let names = try XCTUnwrap(DeepNesting.onSmallStack {
            CallGraphBuilder.callSites(in: body, language: .python).map(\.name)
        }, "the walk crashed or did not finish")

        XCTAssertEqual(names, (0 ..< DeepNesting.depth).map { "f\($0)" })
        withExtendedLifetime(body) {}
    }

    func testBindingsOfADeeplyNestedBodyAndPatternFitASmallStack() throws {
        // `((…(x,)…),) = f0(f1(…))`, as Python reads it.
        let name = DeepNesting.node("x", "identifier", text: "x")
        var pattern = DeepNesting.node("tuple-last", "tuple_pattern", children: [name])
        for level in (0 ..< DeepNesting.depth).reversed() {
            let field = level == 0 ? "left" : nil
            pattern = DeepNesting.node("tuple-\(level)", "tuple_pattern", field: field, children: [pattern])
        }
        let calls = DeepNesting.nestedCalls()
        let right = DeepNesting.node(calls.id.rawValue, calls.kind, field: "right", children: calls.children)
        let assignment = DeepNesting.node("assign", "assignment", children: [pattern, right])
        let body = DeepNesting.node("block", "block", children: [assignment])

        let names = try XCTUnwrap(DeepNesting.onSmallStack {
            CallResolver.localBindings(in: body, language: .python)
        }, "the walk crashed or did not finish")

        XCTAssertEqual(names, ["x"])
        withExtendedLifetime(body) {}
    }
}
