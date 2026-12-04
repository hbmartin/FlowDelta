import FlowDeltaCore
import FlowDeltaParse
import Foundation
import XCTest

/// Source files whose function `g` returns nested calls `f(f(…1…))`, in each language FlowDelta parses.
enum NestedCallSource {
    static let languages: [SourceLanguage] = [.swift, .python, .typescript, .javascript, .go]

    static func path(_ language: SourceLanguage) -> String {
        switch language {
        case .swift: "Nested.swift"
        case .python: "nested.py"
        case .typescript: "nested.ts"
        case .javascript: "nested.js"
        case .go: "nested.go"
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

/// Runs `body` on a new thread with a 512 KB stack, the size of the stacks of Swift concurrency's and Dispatch's
/// threads on Darwin, waits for it and returns its result.
func onSmallStack<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) throws -> Value {
    let box = ResultBox<Value>()
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        box.result = Result { try body() }
        done.signal()
    }
    thread.stackSize = 512 * 1024
    thread.start()
    done.wait()
    return try box.result.get()
}

private final class ResultBox<Value>: @unchecked Sendable {
    var result: Result<Value, any Error> = .failure(CancellationError())
}
