import FlowDeltaCore
import XCTest

/// A location names a line of a file on one side. It resolves to the innermost function delta whose declaration
/// on that side covers the line, then to the node in it the line belongs to: the innermost covering node, and
/// among nodes beside one another, a changed one, then a statement, then the first.
final class ExplainLocationTests: XCTestCase {
    private typealias Node = ExplainFixture.Node

    private let path = ExplainFixture.path
    private let explainer = FlowExplainer(report: ExplainFixture.report())

    private func deltaID(_ name: String, in function: String = "shippingTotal") -> StableID {
        ExplainFixture.deltaID(name, in: function)
    }

    private func assertNotFound(
        _ query: FlowExplainQuery,
        in explainer: FlowExplainer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try explainer.explain(query), "\(query)", file: file, line: line) { error in
            XCTAssertEqual(error as? FlowExplainError, .notFound(query), file: file, line: line)
        }
    }

    func testALineResolvesToTheNodeOnIt() throws {
        let expected = [2: "r0", 3: "t", 4: "f", 5: "i", 6: "x", 9: "fee", 10: "ret"]
        for (line, name) in expected.sorted(by: { $0.key < $1.key }) {
            let explanation = try explainer.explain(.location(path: path, line: line))
            XCTAssertEqual(explanation.node?.id, deltaID(name), "line \(line)")
            XCTAssertEqual(explanation.side, .target, "line \(line)")
        }
        let dotted = try explainer.explain(.location(path: "./Sources/Cart.swift", line: 6))
        XCTAssertEqual(dotted.node?.id, deltaID("x"))
    }

    func testALineWithoutANodeExplainsItsFunction() throws {
        // The signature, the closing braces of `if` and `for`, and the function's own closing brace.
        for line in [1, 7, 8, 11] {
            let explanation = try explainer.explain(.location(path: path, line: line))
            XCTAssertNil(explanation.node, "line \(line)")
            XCTAssertEqual(explanation.function.name, "Cart.shippingTotal(items: [Item])")
            XCTAssertEqual(explanation.side, .target)
        }
    }

    /// A node named `name` on the 1-based `line`, spanning `columns`.
    private func node(
        _ name: String,
        _ state: DeltaState,
        _ kind: FlowNodeKind = .basicBlock,
        line: Int,
        columns: Range<Int>
    ) -> Node {
        Node(
            name: name,
            state: state,
            kind: kind,
            lines: line ... line,
            startColumn: columns.lowerBound,
            endColumn: columns.upperBound
        )
    }

    func testNodesBesideOneAnotherPreferAChangedStatementThenTheFirst() throws {
        let function = ExplainFixture.function(nodes: [
            // `if priority { total += 15 }`: a retained header beside a modified statement.
            node("if", .retained, .condition, line: 2, columns: 7 ..< 15),
            node("add", .modified, line: 2, columns: 18 ..< 29),
            // `guard ok else { return 0 }`: an added header beside an added statement.
            node("ok", .added, .condition, line: 3, columns: 10 ..< 12),
            node("zero", .added, line: 3, columns: 20 ..< 28),
            // `a(); b()`: two affected statements.
            node("a", .affected, line: 4, columns: 4 ..< 7),
            node("b", .affected, line: 4, columns: 9 ..< 12)
        ])
        let explainer = FlowExplainer(report: ExplainFixture.report([function]))

        for (line, name) in [(2, "add"), (3, "zero"), (4, "a")] {
            XCTAssertEqual(try explainer.explain(.location(path: path, line: line)).node?.id, deltaID(name))
        }
    }

    func testANodeInsideAnotherWinsWhateverItsState() throws {
        // A modified call spans lines 2–4, and the retained statement of its trailing closure is on line 3.
        let function = ExplainFixture.function(nodes: [
            Node(name: "call", state: .modified, label: "items.forEach { … }", lines: 2 ... 4, endColumn: 5),
            Node(name: "print", label: "print($0)", lines: 3 ... 3, startColumn: 8, endColumn: 17)
        ])
        let explainer = FlowExplainer(report: ExplainFixture.report([function]))

        for (line, name) in [(2, "call"), (3, "print"), (4, "call")] {
            XCTAssertEqual(try explainer.explain(.location(path: path, line: line)).node?.id, deltaID(name))
        }
    }

    func testALineOfANestedFunctionResolvesToTheNestedFunction() throws {
        // `outer` declares `inner` on lines 2–4, which `outer`'s declaration node also covers.
        let outer = ExplainFixture.function(
            "outer",
            qualifiedName: "outer()",
            name: "outer",
            lines: 1 ... 6,
            nodes: [
                Node(name: "decl", state: .modified, label: "func inner() { … }", lines: 2 ... 4, endColumn: 5),
                Node(name: "ret", state: .modified, label: "return inner() + 1", lines: 5 ... 5)
            ]
        )
        let inner = ExplainFixture.function(
            "inner",
            qualifiedName: "inner()",
            name: "inner",
            lines: 2 ... 4,
            nodes: [Node(name: "ret", state: .modified, label: "return 2", lines: 3 ... 3, startColumn: 8)]
        )
        let explainer = FlowExplainer(report: ExplainFixture.report([outer, inner]))

        let expected: [(Int, String, String?)] = [
            (1, "outer()", nil), (2, "inner()", nil), (3, "inner()", "ret"), (4, "inner()", nil),
            (5, "outer()", "ret"), (6, "outer()", nil)
        ]
        for (line, function, node) in expected {
            let explanation = try explainer.explain(.location(path: path, line: line))
            XCTAssertEqual(explanation.function.name, function, "line \(line)")
            let key = String(function.dropLast(2))
            XCTAssertEqual(explanation.node?.id, node.map { deltaID($0, in: key) }, "line \(line)")
        }
    }

    func testTheBaseIsReadWhereNoTargetFunctionCoversTheLine() throws {
        // `legacyDiscount` was removed from base lines 13–15, and the target file ends at line 11.
        let removed = try explainer.explain(.location(path: path, line: 14))
        XCTAssertEqual(removed.node?.id, deltaID("d", in: "legacyDiscount"))
        XCTAssertEqual(removed.function.name, "Cart.legacyDiscount(_ total: Int)")
        XCTAssertEqual(removed.side, .base)

        let declaration = try explainer.explain(.location(path: path, line: 13))
        XCTAssertNil(declaration.node)
        XCTAssertEqual(declaration.function.name, "Cart.legacyDiscount(_ total: Int)")
        XCTAssertEqual(declaration.side, .base)

        // Base line 9 held the removed `print(fee)`, but target line 9 is `let fee`, and the target wins.
        let target = try explainer.explain(.location(path: path, line: 9))
        XCTAssertEqual(target.node?.id, deltaID("fee"))
        XCTAssertEqual(target.side, .target)
    }

    func testASideCanBeAskedFor() throws {
        let query = FlowExplainQuery.location(path: path, line: 9, side: .base)
        let base = try explainer.explain(query)
        XCTAssertEqual(base.node?.id, deltaID("p"))
        XCTAssertEqual(base.side, .base)
        XCTAssertEqual(base.query, query)

        assertNotFound(.location(path: path, line: 14, side: .target), in: explainer)
        assertNotFound(.location(path: path, line: 16, side: .base), in: explainer)
    }

    func testOnlyATargetCallableStopsTheFallbackToTheBase() throws {
        // A type that spans both files does not hide the removed method's base lines.
        let cart = EntityChange(
            kind: .modified,
            old: ExplainFixture.entity("Cart", kind: .type, qualifiedName: "Cart", name: "Cart", lines: 1 ... 16),
            new: ExplainFixture.entity("Cart", kind: .type, qualifiedName: "Cart", name: "Cart", lines: 1 ... 20),
            confidence: nil
        )
        let typed = FlowExplainer(report: ExplainFixture.report(entities: [cart]))
        XCTAssertEqual(try typed.explain(.location(path: path, line: 14)).side, .base)

        // An unchanged method on target lines 13–15 does, though the base is still there for the asking.
        let tax = EntityChange(
            kind: .unchanged,
            old: ExplainFixture.entity("tax", qualifiedName: "Cart.tax()", name: "tax", lines: 17 ... 19),
            new: ExplainFixture.entity("tax", qualifiedName: "Cart.tax()", name: "tax", lines: 13 ... 15),
            confidence: nil
        )
        let declared = FlowExplainer(report: ExplainFixture.report(entities: [tax]))
        assertNotFound(.location(path: path, line: 14), in: declared)
        let base = try declared.explain(.location(path: path, line: 14, side: .base))
        XCTAssertEqual(base.function.name, "Cart.legacyDiscount(_ total: Int)")
    }

    func testTheBaseIsReadInTheFileTheBaseDeclarationIsIn() throws {
        // `price` moved from Old.swift lines 3–6 to Pricing.swift lines 6–9, and the report files it under
        // Pricing.swift. Pricing.swift's base has nothing on line 4.
        let price = ExplainFixture.function(
            "price",
            qualifiedName: "price(_ value: Int)",
            name: "price",
            path: "Sources/Pricing.swift",
            oldPath: "Sources/Old.swift",
            lines: 6 ... 9,
            oldLines: 3 ... 6,
            nodes: [Node(
                name: "double",
                state: .modified,
                label: "let doubled = value * 3",
                oldLabel: "let doubled = value * 2",
                lines: 7 ... 7,
                oldLines: 4 ... 4
            )],
            kind: .moved
        )
        let explainer = FlowExplainer(report: ExplainFixture.report([price]))

        let old = try explainer.explain(.location(path: "Sources/Old.swift", line: 4))
        XCTAssertEqual(old.node?.id, deltaID("double", in: "price"))
        XCTAssertEqual(old.side, .base)
        let new = try explainer.explain(.location(path: "Sources/Pricing.swift", line: 7))
        XCTAssertEqual(new.node?.id, deltaID("double", in: "price"))
        XCTAssertEqual(new.side, .target)

        assertNotFound(.location(path: "Sources/Pricing.swift", line: 4), in: explainer)
        assertNotFound(.location(path: "Sources/Pricing.swift", line: 4, side: .base), in: explainer)
        assertNotFound(.location(path: "Sources/Old.swift", line: 7, side: .target), in: explainer)
    }

    func testALegacyEntityWithoutAPathUsesItsSnapshotOnTheRequestedSide() throws {
        let base = RevisionIdentity("base")
        let head = RevisionIdentity("head")
        let oldPath = "Sources/Old.swift"
        let newPath = "Sources/New.swift"
        let function = ExplainFixture.function(
            path: "",
            oldPath: "",
            nodes: [Node(name: "calculation", state: .modified, label: "return cost", lines: 2 ... 2)]
        )
        let file = FileFlowDelta(
            comparison: FileComparison(
                old: SourceSnapshot(path: oldPath, revision: base, language: .swift, text: ""),
                new: SourceSnapshot(path: newPath, revision: head, language: .swift, text: "")
            ),
            entityChanges: [function.entityChange],
            functionDeltas: [function]
        )
        let explainer = FlowExplainer(report: RevisionFlowDeltaReport(base: base, target: head, files: [file]))

        XCTAssertEqual(try explainer.explain(.location(path: oldPath, line: 3, side: .base)).side, .base)
        XCTAssertEqual(try explainer.explain(.location(path: newPath, line: 3, side: .target)).side, .target)
        assertNotFound(.location(path: newPath, line: 3, side: .base), in: explainer)
    }
}
