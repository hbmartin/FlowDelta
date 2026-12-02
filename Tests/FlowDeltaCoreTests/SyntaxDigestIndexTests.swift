import FlowDeltaCore
import XCTest

final class SyntaxDigestIndexTests: XCTestCase {
    private let range = SourceRange(
        start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
        end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
    )

    private func node(
        _ id: String,
        _ kind: String,
        text: String = "",
        isNamed: Bool = true,
        children: [SyntaxNode] = []
    ) -> SyntaxNode {
        SyntaxNode(
            id: StableID(rawValue: id),
            kind: kind,
            range: range,
            text: text,
            isNamed: isNamed,
            children: children
        )
    }

    /// A small tree with named, anonymous and comment leaves.
    private var tree: SyntaxNode {
        node("root", "source_file", children: [
            node("f", "function_declaration", children: [
                node("kw", "func", text: " func ", isNamed: false),
                node("name", "simple_identifier", text: " run "),
                node("c", "comment", text: "// note"),
                node("body", "statements", children: [
                    node("call", "call_expression", children: [
                        node("callee", "simple_identifier", text: "print"),
                        node("arg", "integer_literal", text: "1")
                    ])
                ])
            ]),
            node("empty", "statements")
        ])
    }

    func testEveryDigestEqualsTheNodesStructuralDigest() {
        let root = tree
        let index = SyntaxDigestIndex(root)

        XCTAssertEqual(index.count, root.descendants.count)
        XCTAssertEqual(index.ids, root.descendants.map(\.id))
        XCTAssertEqual(index.digests, root.descendants.map(\.structuralDigest))
        XCTAssertEqual(index.rootDigest, root.structuralDigest)
        for descendant in root.descendants {
            XCTAssertEqual(index.digest(of: descendant.id), descendant.structuralDigest, descendant.id.rawValue)
        }
        XCTAssertNil(index.digest(of: StableID(rawValue: "missing")))
    }

    func testSizesCountEachSubtreeInPreorder() {
        let index = SyntaxDigestIndex(tree)

        XCTAssertEqual(index.sizes, [10, 8, 1, 1, 1, 4, 3, 1, 1, 1])
        XCTAssertEqual(index.position(of: StableID(rawValue: "body")), 5)
        XCTAssertEqual(index.sizes[0], index.count)
    }

    func testDuplicateIDsResolveToTheFirstInPreorder() {
        let root = node("root", "pair", children: [
            node("same", "identifier", text: "a"),
            node("same", "identifier", text: "b")
        ])
        let index = SyntaxDigestIndex(root)

        XCTAssertEqual(index.position(of: StableID(rawValue: "same")), 1)
        XCTAssertEqual(index.digest(of: StableID(rawValue: "same")), root.children[0].structuralDigest)
    }

    func testDeepTreesNeedNoRecursion() {
        let leaf = node("leaf", "identifier", text: "x")
        var deep = leaf
        for level in 0 ..< 2000 {
            deep = node("n\(level)", "parenthesized_expression", children: [deep])
        }
        let index = SyntaxDigestIndex(deep)

        XCTAssertEqual(index.count, 2001)
        XCTAssertEqual(index.sizes.first, 2001)
        XCTAssertEqual(index.digests.last, leaf.structuralDigest)
        XCTAssertEqual(index.rootDigest, deep.structuralDigest)
    }
}
