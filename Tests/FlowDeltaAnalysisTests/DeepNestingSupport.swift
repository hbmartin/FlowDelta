import FlowDeltaCore
import FlowDeltaParse
import Foundation
import XCTest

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

    /// What `work` returns, or throws, on a new thread with a 512 KB stack, the size of the stacks of Swift
    /// concurrency's and Dispatch's threads on Darwin. Throws `SmallStackTimeout` when `work` does not finish within
    /// a minute.
    ///
    /// Freeing a deep tree recurses too, so the thread must never free what `work` captures or returns. It lets go
    /// of `work` and of the result before it signals, while this call still holds `work`, so whatever `work`
    /// captured is freed on the caller's stack. Before, the thread let go of `work` only as it exited, which could
    /// be after the caller had let go of the tree, and then the thread freed a 5,000-level tree on its 512 KB stack.
    static func onSmallStack<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) throws -> Value {
        let handoff = SmallStackHandoff(work)
        let thread = Thread { handoff.run() }
        thread.stackSize = 512 * 1024
        thread.start()
        return try withExtendedLifetime(work) {
            guard handoff.wait(seconds: 60) else {
                throw SmallStackTimeout()
            }
            return try handoff.takeResult().get()
        }
    }

    /// `onSmallStack`'s work did not finish within a minute.
    struct SmallStackTimeout: Error, CustomStringConvertible {
        var description: String {
            "the work on the small stack did not finish within a minute"
        }
    }
}

/// Source files whose function `g` returns nested calls `f(f(…1…))`, in each language FlowDelta parses.
enum NestedCallSource {
    static let languages: [SourceLanguage] = [.swift, .python, .typescript, .javascript, .go, .rust]

    static func path(_ language: SourceLanguage) -> String {
        switch language {
        case .swift: "Nested.swift"
        case .python: "nested.py"
        case .typescript: "nested.ts"
        case .javascript: "nested.js"
        case .go: "nested.go"
        case .rust: "nested.rs"
        }
    }

    /// The file with `g` returning `calls` nested calls; 0 returns `1`.
    static func text(_ language: SourceLanguage, nesting calls: Int) -> String {
        let value = String(repeating: "f(", count: calls) + "1" + String(repeating: ")", count: calls)
        return switch language {
        case .swift:
            "func f(_ x: Int) -> Int { x }\nfunc g() -> Int { return \(value) }\n"
        case .python:
            "def f(x):\n    return x\n\ndef g():\n    return \(value)\n"
        case .typescript:
            "function f(x: number): number { return x }\nfunction g(): number { return \(value) }\n"
        case .javascript:
            "function f(x) { return x }\nfunction g() { return \(value) }\n"
        case .go:
            "package nested\n\nfunc f(x int) int { return x }\n\nfunc g() int { return \(value) }\n"
        case .rust:
            "fn f(x: i32) -> i32 { x }\n\nfn g() -> i32 { return \(value); }\n"
        }
    }

    static func snapshot(
        _ language: SourceLanguage,
        nesting calls: Int,
        revision: String = "target"
    ) -> SourceSnapshot {
        SourceSnapshot(
            path: path(language),
            revision: RevisionIdentity(revision),
            language: language,
            text: text(language, nesting: calls)
        )
    }

    /// A comparison that changes `g` from returning `1` to returning `calls` nested calls, and changes `Other.swift`.
    static func comparison(_ language: SourceLanguage, nesting calls: Int) -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: snapshot(language, nesting: 0, revision: "base"),
                new: snapshot(language, nesting: calls, revision: "target")
            ),
            FileComparison(
                old: SourceSnapshot(path: "Other.swift", revision: base, language: .swift, text: otherText(1)),
                new: SourceSnapshot(path: "Other.swift", revision: target, language: .swift, text: otherText(2))
            )
        ])
    }

    /// The most nested calls `g` can return while the file stays within `AnalysisLimits.maximumSyntaxDepth`.
    static func deepestNesting(_ language: SourceLanguage) throws -> Int {
        let limit = AnalysisLimits.maximumSyntaxDepth
        let one = try SourceSyntaxParser().parse(snapshot(language, nesting: 1)).root.height
        let two = try SourceSyntaxParser().parse(snapshot(language, nesting: 2)).root.height
        let perCall = two - one
        let nesting = 1 + (limit - one) / perCall
        let height = try SourceSyntaxParser().parse(snapshot(language, nesting: nesting)).root.height
        XCTAssertLessThanOrEqual(height, limit, "\(language)")
        XCTAssertGreaterThan(height + perCall, limit, "\(language)")
        return nesting
    }

    private static func otherText(_ value: Int) -> String {
        "func other(_ flag: Bool) -> Int {\n    if flag {\n        return \(value)\n    }\n    return 0\n}\n"
    }
}

/// Hands `onSmallStack`'s work to its thread and the outcome back. The thread clears both before it signals, and the
/// waiting thread reads them only after, so the semaphore orders every access.
private final class SmallStackHandoff<Value>: @unchecked Sendable {
    private var work: (@Sendable () throws -> Value)?
    private var result: Result<Value, any Error>?
    private let finished = DispatchSemaphore(value: 0)

    init(_ work: @escaping @Sendable () throws -> Value) {
        self.work = work
    }

    /// Runs the work on the calling thread, keeps its outcome, and signals. The work's last reference on this thread
    /// goes when `outcome()` returns, before the signal.
    func run() {
        result = outcome()
        finished.signal()
    }

    private func outcome() -> Result<Value, any Error> {
        guard let work = work.take() else {
            return .failure(CancellationError())
        }
        return Result { try work() }
    }

    func wait(seconds: Int) -> Bool {
        finished.wait(timeout: .now() + .seconds(seconds)) == .success
    }

    /// The outcome, which this handoff then no longer holds, so the thread never frees it.
    func takeResult() -> Result<Value, any Error> {
        result.take() ?? .failure(CancellationError())
    }
}
