@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import XCTest

/// The noise classifier reads a body's tokens without recursion, so comparing deeply nested bodies fits even the
/// 512 KB stack of a Swift concurrency thread.
final class FlowNoiseDeepSyntaxTests: XCTestCase {
    func testTokensOfADeepTreeFitASmallStack() throws {
        let rules = LanguageProfile.profile(for: .swift).noise
        // The test keeps the tree, so the small stack never frees it: freeing a tree recurses too.
        let tree = Tree(Self.groups(depth: 5000))

        let tokens = try withExtendedLifetime(tree) {
            try onSmallStack { [unowned tree] in
                FlowNoiseClassifier.tokens(of: tree.root, rules: rules)
            }
        }

        let opening = Array(repeating: "(", count: 5000)
        XCTAssertEqual(tokens.map(\.text), opening + ["1"] + opening.map { _ in ")" })
        XCTAssertEqual(tokens.filter(\.isOptionalParenthesis).count, 10000)
    }

    func testTokensKeepTheirOrderAroundStatements() {
        let rules = LanguageProfile.profile(for: .swift).noise
        let statement = Self.node("return_statement", children: [
            Self.node("return", text: "return", isNamed: false),
            Self.groups(depth: 2)
        ])

        let tokens = FlowNoiseClassifier.tokens(of: statement, rules: rules)

        XCTAssertEqual(tokens.map(\.text), ["return", "(", "(", "1", ")", ")"])
        XCTAssertEqual(tokens.map(\.isOptionalParenthesis), [false, true, true, false, true, true])
    }

    private final class Tree: Sendable {
        let root: SyntaxNode

        init(_ root: SyntaxNode) {
            self.root = root
        }
    }

    /// `depth` parenthesized expressions, each grouping the next, around the literal `1`.
    private static func groups(depth: Int) -> SyntaxNode {
        var node = Self.node("integer_literal", text: "1")
        for _ in 0 ..< depth {
            node = Self.node("parenthesized_expression", children: [
                Self.node("(", text: "(", isNamed: false),
                node,
                Self.node(")", text: ")", isNamed: false)
            ])
        }
        return node
    }

    private static func node(
        _ kind: String,
        text: String = "",
        isNamed: Bool = true,
        children: [SyntaxNode] = []
    ) -> SyntaxNode {
        let location = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        return SyntaxNode(
            id: StableID(rawValue: UUID().uuidString),
            kind: kind,
            range: SourceRange(start: location, end: location),
            text: text,
            isNamed: isNamed,
            children: children
        )
    }
}
