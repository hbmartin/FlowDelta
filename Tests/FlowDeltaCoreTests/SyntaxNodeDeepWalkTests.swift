import FlowDeltaCore
import Foundation
import XCTest

/// `SyntaxNode`'s walks visit a tree without recursion, so a deeply nested tree fits even the 512 KB stack of a
/// Dispatch or Swift concurrency thread.
final class SyntaxNodeDeepWalkTests: XCTestCase {
    private static let depth = 5000

    func testWalksOfADeepTreeFitASmallStack() throws {
        // The test keeps the tree, so the small stack never frees it: freeing a tree recurses too.
        let tree = Tree(Self.chain(depth: Self.depth))
        let root = tree.root

        let walked = try withExtendedLifetime(tree) {
            try onSmallStack { [unowned tree] in
                Walked(
                    count: tree.root.descendants.count,
                    height: tree.root.height,
                    tokens: tree.root.normalizedTokens,
                    deepest: tree.root.firstDescendant(kind: "integer_literal")?.id,
                    digest: tree.root.structuralDigest
                )
            }
        }

        XCTAssertEqual(walked.count, 2 * Self.depth + 1)
        XCTAssertEqual(walked.height, Self.depth + 1)
        XCTAssertEqual(walked.tokens, Array(repeating: "(", count: Self.depth) + ["1"])
        XCTAssertEqual(walked.deepest, StableID(rawValue: "leaf"))
        XCTAssertEqual(walked.digest, SyntaxDigestIndex(root).rootDigest)
    }

    func testWalksKeepTheirOrder() {
        let root = Self.chain(depth: 3)

        XCTAssertEqual(root.descendants.map(\.id.rawValue), ["0", "open0", "1", "open1", "2", "open2", "leaf"])
        XCTAssertEqual(root.normalizedTokens, ["(", "(", "(", "1"])
        XCTAssertEqual(root.firstDescendant(kind: "parenthesized_expression")?.id, root.id)
        XCTAssertNil(root.firstDescendant(kind: "missing"))
        XCTAssertEqual(root.structuralDigest, SyntaxDigestIndex(root).rootDigest)
    }

    private final class Tree: Sendable {
        let root: SyntaxNode

        init(_ root: SyntaxNode) {
            self.root = root
        }
    }

    private struct Walked: Sendable {
        let count: Int
        let height: Int
        let tokens: [String]
        let deepest: StableID?
        let digest: String
    }

    /// `depth` nested parenthesized expressions, each an opening token followed by the next, around a literal.
    private static func chain(depth: Int) -> SyntaxNode {
        let range = SourceRange(
            start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
            end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        )
        var node = SyntaxNode(id: StableID(rawValue: "leaf"), kind: "integer_literal", range: range, text: "1")
        for level in (0 ..< depth).reversed() {
            let open = SyntaxNode(
                id: StableID(rawValue: "open\(level)"),
                kind: "(",
                range: range,
                text: " ( ",
                isNamed: false
            )
            node = SyntaxNode(
                id: StableID(rawValue: "\(level)"),
                kind: "parenthesized_expression",
                range: range,
                text: "",
                children: [open, node]
            )
        }
        return node
    }
}

/// Runs `body` on a new thread with a 512 KB stack, the size of the stacks of Swift concurrency's and Dispatch's
/// threads on Darwin, waits for it and returns its result.
private func onSmallStack<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) throws -> Value {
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
