import FlowDeltaCore
import XCTest

extension SyntaxDefUseTests {
    func testJavaScriptAndTypeScriptLoopHeadersAndJoinsDoNotExecuteTheBody() throws {
        let fixtures: [(String, SourceLanguage, String)] = [
            ("sum.js", .javascript, "xs"), ("sum.ts", .typescript, "xs: number[]")
        ]
        for (path, language, parameter) in fixtures {
            let edges = try dataEdges(path: path, language: language, text: """
            function sum(\(parameter)) {
                let total = 0;
                for (const x of xs) {
                    use(total);
                    total = total + x;
                }
                return total;
            }
            """)
            for reader in ["use(total);", "return total;"] {
                let definitions = edges.filter { $0.symbol == "total" && $0.use == reader }.map(\.definition)
                XCTAssertEqual(Set(definitions), ["let total = 0;", "total = total + x;"], path)
            }
            XCTAssertTrue(edges.contains { $0.matches("xs", "Entry", "loop for (const x of xs)") }, path)
            XCTAssertTrue(edges.contains { $0.matches("x", "loop for (const x of xs)", "total = total + x;") }, path)
            XCTAssertFalse(edges.contains { $0.symbol == "total" && $0.use.hasPrefix("loop ") }, path)
            XCTAssertFalse(edges.contains { $0.definition == "after loop" || $0.use == "after loop" }, path)
        }
    }

    func testLexicalLoopHeadersUseTheirUntruncatedSource() throws {
        let name = String(repeating: "index", count: 24)
        let edges = try dataEdges(path: "header.js", language: .javascript, text: """
        function advance(seed, limit, step) {
            for (let \(name) = seed; \(name) < limit; \(name) += step) { use(\(name)); }
        }
        """)
        let headerInputs = edges.filter { $0.definition == "Entry" && $0.use.hasPrefix("loop for") }.map(\.symbol)
        XCTAssertEqual(Set(headerInputs), ["seed", "limit", "step"])
    }
}
