import FlowDeltaCore
import FlowDeltaParse
import XCTest

/// Pins how FlowDelta reads tree-sitter-go 0.25: the `statement_list` it wraps block and case statements in is
/// spliced out, so the analysis sees each statement as a direct child of its block or case, as it did before.
final class GoGrammarTests: XCTestCase {
    func testBlockAndCaseStatementsAreDirectChildren() throws {
        let tree = try parse("""
        package p
        func f(v any) {
            a()
            switch v.(type) {
            case int:
                b()
                c()
            default:
            }
            select {
            case x := <-ch:
                use(x)
            }
        }
        """)

        XCTAssertEqual(tree.errorCount, 0)
        let all = [tree.root] + tree.root.descendants
        XCTAssertFalse(all.contains { $0.kind == "statement_list" })
        let body = try XCTUnwrap(all.first { $0.kind == "function_declaration" }?.firstChild(fieldName: "body"))
        XCTAssertEqual(body.children.filter(\.isNamed).map(\.kind), [
            "expression_statement", "type_switch_statement", "select_statement"
        ])
        let intCase = try XCTUnwrap(all.first { $0.kind == "type_case" })
        XCTAssertEqual(intCase.children.filter { $0.kind == "expression_statement" }.map(\.text), ["b()", "c()"])
        let receive = try XCTUnwrap(all.first { $0.kind == "communication_case" })
        XCTAssertEqual(receive.children.filter { $0.kind == "expression_statement" }.map(\.text), ["use(x)"])
    }

    func testSplicedStatementsSitBetweenTheirBlocksBraces() throws {
        let tree = try parse("""
        package p
        func f() {
            a()
            b()
        }
        """)
        let body = try XCTUnwrap(tree.root.descendants.first { $0.kind == "block" })
        let statements = body.children.filter(\.isNamed)
        XCTAssertEqual(statements.map(\.text), ["a()", "b()"])
        XCTAssertEqual(Set(statements.map(\.id)).count, 2, "Spliced statements have distinct identities")
        XCTAssertEqual(body.children.first?.kind, "{")
        XCTAssertEqual(body.children.last?.kind, "}")
    }

    func testGenericTypeAliasesParse() throws {
        let tree = try parse("""
        package p
        type Pair[K comparable, V any] = map[K]V
        """)

        // Before 0.25 the type parameters of an alias were an `ERROR`.
        XCTAssertFalse(tree.root.descendants.contains { $0.kind == "ERROR" })
        XCTAssertTrue(tree.root.descendants.contains { $0.kind == "type_alias" })
    }

    private func parse(_ text: String) throws -> SyntaxTree {
        try SourceSyntaxParser().parse(
            SourceSnapshot(path: "p/f.go", revision: RevisionIdentity("r"), language: .go, text: text)
        )
    }
}
