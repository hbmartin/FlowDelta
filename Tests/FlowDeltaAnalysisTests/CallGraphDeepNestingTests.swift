@testable import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// The call graph's walks over a callable's body keep their own stack, so a body nested thousands of levels deep
/// cannot overflow the thread that a synchronous `analyze` runs on, which may have a stack of only 512 KB.
final class CallGraphDeepNestingTests: XCTestCase {
    private static let depth = 5000

    func testCallSitesOfADeeplyNestedBodyFitASmallStackInSourceOrder() throws {
        let body = Self.nestedCalls()

        let names = try XCTUnwrap(Self.onSmallStack {
            CallGraphBuilder.callSites(in: body, language: .python).map(\.name)
        }, "the walk crashed or did not finish")

        XCTAssertEqual(names, (0 ..< Self.depth).map { "f\($0)" })
        withExtendedLifetime(body) {}
    }

    func testBindingsOfADeeplyNestedBodyAndPatternFitASmallStack() throws {
        // `((…(x,)…),) = f0(f1(…))`, as Python reads it.
        let name = Self.node("x", "identifier", text: "x")
        var pattern = Self.node("tuple-last", "tuple_pattern", children: [name])
        for level in (0 ..< Self.depth).reversed() {
            let field = level == 0 ? "left" : nil
            pattern = Self.node("tuple-\(level)", "tuple_pattern", field: field, children: [pattern])
        }
        let calls = Self.nestedCalls()
        let right = Self.node(calls.id.rawValue, calls.kind, field: "right", children: calls.children)
        let assignment = Self.node("assign", "assignment", children: [pattern, right])
        let body = Self.node("block", "block", children: [assignment])

        let names = try XCTUnwrap(Self.onSmallStack {
            CallResolver.localBindings(in: body, language: .python)
        }, "the walk crashed or did not finish")

        XCTAssertEqual(names, ["x"])
        withExtendedLifetime(body) {}
    }

    // MARK: Support

    /// `f0(f1(…f4999()…))`, as Python reads it.
    private static func nestedCalls() -> SyntaxNode {
        var call: SyntaxNode?
        for level in (0 ..< depth).reversed() {
            call = node("call-\(level)", "call", children: [
                node("f-\(level)", "identifier", field: "function", text: "f\(level)"),
                node("arguments-\(level)", "argument_list", field: "arguments", children: call.map { [$0] } ?? [])
            ])
        }
        return call ?? node("empty", "block")
    }

    private static func node(
        _ id: String,
        _ kind: String,
        field: String? = nil,
        text: String = "",
        children: [SyntaxNode] = []
    ) -> SyntaxNode {
        let start = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        return SyntaxNode(
            id: StableID(rawValue: id),
            kind: kind,
            fieldName: field,
            range: SourceRange(start: start, end: start),
            text: text,
            children: children
        )
    }

    /// What `work` returns on a thread with a 512 KB stack, or nil when it does not finish within a minute. The
    /// caller keeps the tree alive until then, so that the thread never frees it.
    private static func onSmallStack<Value: Sendable>(_ work: @escaping @Sendable () -> Value) -> Value? {
        let result = ResultBox<Value>()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            result.value = work()
            finished.signal()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        return finished.wait(timeout: .now() + 60) == .success ? result.value : nil
    }
}

/// A value that one thread writes before it signals a semaphore and another reads after waiting on it.
private final class ResultBox<Value>: @unchecked Sendable {
    var value: Value?
}
