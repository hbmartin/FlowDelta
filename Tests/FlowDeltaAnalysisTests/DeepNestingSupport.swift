import FlowDeltaCore
import Foundation

/// Syntax trees nested thousands of levels deep, built without the parser and its depth limit, and a thread with a
/// small stack to walk them on: the walks over a body must keep their own stacks, so that a synchronous `analyze`,
/// which runs on its caller's stack, cannot overflow it.
enum DeepNesting {
    static let depth = 5000

    /// `f0(f1(…f4999()…))`, as Python reads it.
    static func nestedCalls() -> SyntaxNode {
        var call: SyntaxNode?
        for level in (0 ..< depth).reversed() {
            let arguments = [node("open-\(level)", "(", text: "(", isNamed: false)] + (call.map { [$0] } ?? [])
                + [node("close-\(level)", ")", text: ")", isNamed: false)]
            call = node("call-\(level)", "call", children: [
                node("f-\(level)", "identifier", field: "function", text: "f\(level)"),
                node("arguments-\(level)", "argument_list", field: "arguments", children: arguments)
            ])
        }
        return call ?? node("empty", "block")
    }

    /// The tokens of `nestedCalls()` in source order: `f0`, `(`, `f1`, `(`, …, and then every `)`.
    static let nestedCallTokens = (0 ..< depth).flatMap { ["f\($0)", "("] } + Array(repeating: ")", count: depth)

    static func node(
        _ id: String,
        _ kind: String,
        field: String? = nil,
        text: String = "",
        isNamed: Bool = true,
        children: [SyntaxNode] = []
    ) -> SyntaxNode {
        SyntaxNode(
            id: StableID(rawValue: id),
            kind: kind,
            fieldName: field,
            range: zeroRange,
            text: text,
            isNamed: isNamed,
            children: children
        )
    }

    static let zeroRange = SourceRange(
        start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
        end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
    )

    /// What `work` returns on a thread with a 512 KB stack, or nil when it does not finish within a minute. The
    /// caller keeps the tree alive until then, so that the thread never frees it.
    static func onSmallStack<Value: Sendable>(_ work: @escaping @Sendable () -> Value) -> Value? {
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
