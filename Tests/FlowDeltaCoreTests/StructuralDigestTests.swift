import FlowDeltaCore
import XCTest

final class StructuralDigestTests: XCTestCase {
    private func node(
        _ kind: String,
        _ start: Int,
        _ text: String,
        isNamed: Bool = true,
        children: [SyntaxNode] = []
    ) -> SyntaxNode {
        let end = start + text.utf16.count
        return SyntaxNode(
            id: StableID(rawValue: "\(kind)@\(start)"),
            kind: kind,
            range: SourceRange(
                start: SourceLocation(utf8Offset: start, utf16Offset: start, line: 0, utf16Column: start),
                end: SourceLocation(utf8Offset: end, utf16Offset: end, line: 0, utf16Column: end)
            ),
            text: text,
            isNamed: isNamed,
            children: children
        )
    }

    /// `"<text>\n"` as Python's grammar reads it: the plain text belongs to no child.
    private func stringContent(_ text: String) -> SyntaxNode {
        let escape = node("escape_sequence", 1 + text.utf16.count, "\\n")
        return node("string_content", 1, text + "\\n", children: [escape])
    }

    func testANodeWhoseChildrenCoverItKeepsItsDigest() {
        let left = node("identifier", 0, "a")
        let plus = node("+", 2, "+", isNamed: false)
        let right = node("identifier", 4, "b")
        let sum = node("binary_expression", 0, "a + b", children: [left, plus, right])
        let digests = [left, plus, right].map(\.structuralDigest).joined(separator: ",")

        XCTAssertNil(sum.uncoveredTextLabel)
        XCTAssertEqual(sum.structuralDigest, StableDigest.hex("binary_expression[\(digests)]"))
        XCTAssertEqual(left.structuralDigest, StableDigest.hex("identifier:a"))
    }

    func testTextNoChildCoversIsPartOfTheDigest() {
        XCTAssertNotEqual(stringContent("Hello").structuralDigest, stringContent("Bye").structuralDigest)
        XCTAssertEqual(stringContent("Hello").structuralDigest, stringContent("Hello").structuralDigest)
        XCTAssertEqual(stringContent("Hello").uncoveredTextLabel, "{0:5:Hello}")
    }

    func testLiteralContentKeepsItsWhitespace() {
        XCTAssertNotEqual(stringContent(" ").structuralDigest, stringContent("  ").structuralDigest)
        XCTAssertNotEqual(stringContent(" ").structuralDigest, stringContent("").structuralDigest)
    }

    /// Outside literal content, uncovered whitespace and line continuations only separate words.
    func testCodeGapsCompareByTheirWords() {
        func clause(_ keyword: String) -> SyntaxNode {
            let open = node("(", keyword.utf16.count, "(", isNamed: false)
            return node("throws_clause", 0, keyword + "(", children: [open])
        }
        XCTAssertEqual(clause("throws").structuralDigest, clause("throws  ").structuralDigest)
        XCTAssertEqual(clause("throws").structuralDigest, clause("throws \\\n ").structuralDigest)
        XCTAssertEqual(clause("throws").structuralDigest, clause("throws \\\r\n ").structuralDigest)
        XCTAssertNotEqual(clause("throws").structuralDigest, clause("rethrows").structuralDigest)
        XCTAssertEqual(clause(" a  b ").uncoveredTextLabel, "{0:3:a b}")
        XCTAssertNil(clause(" \\\n ").uncoveredTextLabel)
        // A hidden `;` ends a Swift statement; like a line break, it only separates.
        XCTAssertNil(clause(" ; ").uncoveredTextLabel)
        XCTAssertEqual(clause("a;b").uncoveredTextLabel, "{0:3:a b}")
    }

    func testLiteralLineBreaksReadAsLF() {
        XCTAssertEqual(stringContent("a\r\nb").structuralDigest, stringContent("a\nb").structuralDigest)
        XCTAssertNotEqual(stringContent("a\r\nb").structuralDigest, stringContent("ab").structuralDigest)
        XCTAssertEqual(
            node("string_fragment", 0, "a\r\nb").structuralDigest,
            node("string_fragment", 0, "a\nb").structuralDigest
        )
        XCTAssertEqual(node("string_fragment", 0, "a\r\nb").structuralLeafText, "a\nb")
    }

    /// Python's `f"{v = }"` prints `v = ` before the value, so the text up to the `=` and after it counts.
    func testASelfDocumentingInterpolationKeepsItsSpelling() {
        func interpolation(_ expression: String, _ equals: String) -> SyntaxNode {
            let open = node("{", 0, "{", isNamed: false)
            let name = node("identifier", 1 + expression.prefix { $0 == " " }.utf16.count, "v")
            let sign = node("=", 1 + expression.utf16.count, "=", isNamed: false)
            let closeStart = 1 + expression.utf16.count + equals.utf16.count
            let close = node("}", closeStart, "}", isNamed: false)
            return node("interpolation", 0, "{\(expression)\(equals)}", children: [open, name, sign, close])
        }
        XCTAssertEqual(interpolation("v", "=").uncoveredTextLabel, "{=:2:v=}")
        XCTAssertEqual(interpolation("v ", "= ").uncoveredTextLabel, "{=:4:v = }")
        XCTAssertNotEqual(interpolation("v", "=").structuralDigest, interpolation("v ", "=").structuralDigest)
        XCTAssertNotEqual(interpolation("v", "=").structuralDigest, interpolation("v", "= ").structuralDigest)
    }

    /// Hand-built trees often leave every range empty; then no text is uncovered.
    func testAnEmptyRangeUncoversNothing() {
        let zero = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        let leaf = SyntaxNode(
            id: StableID(rawValue: "leaf"),
            kind: "identifier",
            range: SourceRange(start: zero, end: zero),
            text: "x"
        )
        let parent = SyntaxNode(
            id: StableID(rawValue: "parent"),
            kind: "expression_statement",
            range: SourceRange(start: zero, end: zero),
            text: "x; // anything",
            children: [leaf]
        )
        XCTAssertNil(parent.uncoveredTextLabel)
        XCTAssertEqual(parent.structuralDigest, StableDigest.hex("expression_statement[\(leaf.structuralDigest)]"))
    }
}
