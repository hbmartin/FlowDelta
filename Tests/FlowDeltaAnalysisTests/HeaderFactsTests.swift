import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaFlow
import XCTest

final class HeaderFactsTests: XCTestCase {
    // MARK: Header roots

    func testSwiftHeaderRootsLeaveOutKeywordsBracesAndBodies() throws {
        let headers = try headerTexts(path: "run.swift", language: .swift, text: """
        func run(items: [Int?], value: Int?) throws {
            if let value, value > 2 { use(value) } else { other() }
            guard let first = items.first else { return }
            while index < 10 { index += 1 }
            for case let .some(item) in items where item > 0 { use(item) }
            repeat { step() } while (index > 0)
            switch value {
            case let .some(z) where z > 1:
                use(z)
            default:
                break
            }
            do { try work() } catch let error as RunError where error.code > 1 { log(error) } catch { log(error) }
        }
        """)

        XCTAssertEqual(headers["if_statement"], [["let", "value", ",", "value > 2"]])
        XCTAssertEqual(headers["guard_statement"], [["let", "first", "=", "items.first"]])
        XCTAssertEqual(headers["while_statement"], [["index < 10"]])
        XCTAssertEqual(headers["for_statement"], [["case let .some(item)", "in", "items", "where item > 0"]])
        XCTAssertEqual(headers["repeat_while_statement"], [["(index > 0)"]])
        XCTAssertEqual(headers["switch_statement"], [["value"]])
        XCTAssertEqual(headers["switch_entry"], [["case", "let .some(z)", "where", "z > 1"], ["default"]])
        XCTAssertEqual(
            headers["catch_block"],
            [["catch", "let error as RunError", "where error.code > 1"], ["catch"]]
        )
    }

    func testGenericHeaderRootsLeaveOutKeywordsBracesAndBodies() throws {
        let script = try headerTexts(path: "run.ts", language: .typescript, text: """
        function run(items: number[], value: number) {
          if (value > 2) { use(value); } else if (value) { other(); }
          for (const item of items) use(item);
          do { step(); } while (value > 0);
          switch (value) { case 1: use(1); break; default: other(); }
          try { work(); } catch (error) { log(error); }
          const v = value ? 1 : 2;
        }
        """)
        XCTAssertEqual(script["if_statement"], [["(value > 2)"], ["(value)"]])
        XCTAssertEqual(script["for_in_statement"], [["(", "const", "item", "of", "items", ")"]])
        XCTAssertEqual(script["do_statement"], [["(value > 0)"]])
        XCTAssertEqual(script["ternary_expression"], [["value"]])
        XCTAssertEqual(script["switch_statement"], [["(value)"]])
        XCTAssertEqual(script["switch_case"], [["case", "1"]])
        XCTAssertEqual(script["switch_default"], [["default"]])
        XCTAssertEqual(script["catch_clause"], [["catch", "(", "error", ")"]])

        let python = try headerTexts(path: "run.py", language: .python, text: """
        def run(flag, items):
            if (flag):
                pass
            elif flag > 2:
                pass
            match flag:
                case [x, y] if x > 0:
                    use(x)
            try:
                work()
            except ValueError as error:
                log(error)
            except:
                pass
        """)
        XCTAssertEqual(python["if_statement"], [["(flag)"]])
        XCTAssertEqual(python["elif_clause"], [["flag > 2"]])
        XCTAssertEqual(python["match_statement"], [["flag"]])
        XCTAssertEqual(python["case_clause"], [["case", "[x, y]", "if x > 0"]])
        XCTAssertEqual(python["except_clause"], [["except", "ValueError as error"], ["except"]])

        let go = try headerTexts(path: "run.go", language: .go, text: """
        package p
        func run(x int, ch chan int) {
            if v := g(x); v > 0 { x = v }
            switch y := x * 2; y { case 1, 2: x++ }
            select { case v := <-ch: use(v) }
        }
        """)
        XCTAssertEqual(go["if_statement"], [["v := g(x)", ";", "v > 0"]])
        XCTAssertEqual(go["expression_switch_statement"], [["y := x * 2", ";", "y"]])
        XCTAssertEqual(go["select_statement"], [["select"]], "A header without a subject keeps its keyword")
        XCTAssertEqual(go["expression_case"], [["case", "1, 2"]])
        XCTAssertEqual(go["communication_case"], [["case"]], "The receive is a node of its own")
    }

    // MARK: Decision nodes

    func testSwiftDecisionCaseAndCatchNodesCarryOnlyTheirHeaders() throws {
        let built = try BuiltGraph(path: "run.swift", language: .swift, text: """
        func run(value: Int?) {
            switch value {
            case let .some(z) where z > 1:
                use(z)
            default:
                break
            }
            do {
                try work()
            } catch let error as RunError where error.code > 1 {
                log(error)
            } catch {
                log(error)
            }
        }
        """)
        let decision = built.node("switch value")
        let entry = built.node("case let .some(z) where z > 1")
        let typed = built.node("catch let error as RunError where error.code > 1")
        let bare = try XCTUnwrap(built.graph.nodes.first { $0.kind == .catchBlock && $0.label == "catch" })

        XCTAssertEqual(built.rangeText(of: decision), ["value"])
        XCTAssertEqual(built.rangeText(of: entry), ["case let .some(z) where z > 1"])
        XCTAssertEqual(built.rangeText(of: typed), ["catch let error as RunError where error.code > 1"])
        XCTAssertEqual(built.rangeText(of: bare), ["catch"])
        for node in [decision, entry, typed, bare] {
            let texts = node.syntaxIDs.compactMap { built.syntaxByID[$0]?.text }
            XCTAssertFalse(texts.isEmpty, node.label)
            XCTAssertFalse(texts.contains { $0.contains("use(") || $0.contains("log(") }, node.label)
        }
    }

    func testBodyOnlyEditsLeaveDecisionsCasesAndCatchesRetained() throws {
        let fixtures: [(String, SourceLanguage, String, (String, String))] = [
            ("run.swift", .swift, """
            func run(value: Int?) {
                switch value {
                case let .some(z) where z > 1:
                    use(z)
                default:
                    break
                }
                do {
                    try work()
                } catch let error as RunError {
                    log(error)
                } catch {
                    log(error)
                }
                for item in items { use(item) }
            }
            """, ("use(", "consume(")),
            ("run.js", .javascript, """
            function run(value, items) {
              switch (value) { case 1: use(1); break; default: use(0); }
              try { work(); } catch (error) { use(error); }
              for (const item of items) { use(item); }
            }
            """, ("use(", "consume(")),
            ("run.py", .python, """
            def run(value, items):
                match value:
                    case [x, y] if x > 0:
                        use(x)
                try:
                    work()
                except ValueError as error:
                    use(error)
                for item in items:
                    use(item)
            """, ("use(", "consume(")),
            ("run.go", .go, """
            package p
            func run(value int, ch chan int) {
                switch value { case 1: use(1); default: use(0) }
                select { case v := <-ch: use(v) }
                for i := 0; i < value; i++ { use(i) }
            }
            """, ("use(", "consume("))
        ]
        for (path, language, old, (from, to)) in fixtures {
            let function = try delta(path: path, language: language, old: old, new: old.replacingOccurrences(
                of: from,
                with: to
            ))
            let headers = function.nodes.filter { node in
                let kind = (node.new ?? node.old)?.kind
                return kind == .condition || kind == .switchCase || kind == .catchBlock
            }
            XCTAssertFalse(headers.isEmpty, path)
            for node in headers {
                XCTAssertEqual(node.state, .retained, "\(path): \(node.new?.label ?? node.old?.label ?? "")")
            }
        }
    }

    func testHeaderEditsModifyTheirDecision() throws {
        let old = """
        func run(value: Int?) {
            switch value {
            case let .some(z) where z > 1:
                use(z)
            default:
                break
            }
            do {
                try work()
            } catch let error as RunError {
                log(error)
            }
        }
        """
        for (from, to, label) in [
            ("switch value", "switch input", "switch input"),
            ("where z > 1", "where z > 2", "case let .some(z) where z > 2"),
            ("as RunError", "as OtherError", "catch let error as OtherError")
        ] {
            let function = try delta(
                path: "run.swift",
                language: .swift,
                old: old,
                new: old.replacingOccurrences(of: from, with: to)
            )
            let node = try XCTUnwrap(function.nodes.first { $0.new?.label == label }, label)
            XCTAssertEqual(node.state, .modified, label)
        }
    }

    func testGoHeaderInitializersBelongToTheirDecision() throws {
        let old = """
        package p
        func run(x int) {
            if v := g(x); v > 0 { use(v) }
            switch y := g(x); y { case 1: use(y) }
        }
        """
        let function = try delta(
            path: "run.go",
            language: .go,
            old: old,
            new: old.replacingOccurrences(of: "g(x)", with: "h(x)")
        )
        for label in ["if v := h(x); v > 0", "switch y := h(x); y"] {
            let node = try XCTUnwrap(function.nodes.first { $0.new?.label == label }, label)
            XCTAssertEqual(node.state, .modified, label)
        }
    }

    func testGoIfHeaderEndsAtItsBody() throws {
        let old = """
        package p
        func run(x int) int {
            if v := g(x); v > 0 {
                x = v
            }
            return x
        }
        """
        let new = old.replacingOccurrences(of: "x = v\n    }", with: "x = v\n    } else {\n        x = 0\n    }")
        XCTAssertNotEqual(old, new)
        let function = try delta(path: "run.go", language: .go, old: old, new: new)
        let decision = try XCTUnwrap(function.nodes.first { $0.new?.kind == .condition })
        XCTAssertEqual(decision.new?.label, "if v := g(x); v > 0")
        XCTAssertEqual(decision.old?.label, "if v := g(x); v > 0")
        XCTAssertEqual(decision.state, .retained, "Adding an `else` leaves the decision's header as it was")
        XCTAssertEqual(try headerTexts(path: "run.go", language: .go, text: new)["if_statement"], [[
            "v := g(x)", ";", "v > 0"
        ]])
    }

    func testGoSelectIsNamedByItsKeywordAndItsCasesLeaveTheirCommunications() throws {
        let built = try BuiltGraph(path: "run.go", language: .go, text: """
        package p
        func run(x int) {
            select {
            case v := <-ch:
                use(v)
            case ch <- x:
                use(x)
            }
            switch {
            case x > 0:
                use(x)
            }
        }
        """)
        XCTAssertEqual(built.graph.nodes.filter { $0.kind == .condition }.map(\.label), ["select", "switch"])
        let send = built.node("ch <- x")
        let sendCase = built.node("case ch <- x")
        XCTAssertTrue(Set(send.syntaxIDs).isDisjoint(with: sendCase.syntaxIDs), "One node owns the send")
        let receive = built.node("v := <-ch")
        XCTAssertTrue(Set(receive.syntaxIDs).isDisjoint(with: built.node("case v := <-ch").syntaxIDs))
        let readers = try XCTUnwrap(built.dataGraph).edges.filter { $0.symbol == "x" }.map(\.use)
        XCTAssertFalse(readers.contains(sendCase.id), "The send reads x, not its case")
        XCTAssertTrue(readers.contains(send.id))
    }

    // MARK: Helpers

    /// The header roots' texts of each construct kind in the file's first callable, in source order.
    private func headerTexts(path: String, language: SourceLanguage, text: String) throws -> [String: [[String]]] {
        let built = try BuiltGraph(path: path, language: language, text: text)
        var result: [String: [[String]]] = [:]
        let constructs = built.syntaxByID.values.sorted {
            ($0.range.start.utf16Offset, $0.id) < ($1.range.start.utf16Offset, $1.id)
        }
        for construct in constructs {
            let roots = FlowHeaderSyntax.roots(of: construct, language: language)
            guard !roots.isEmpty else { continue }
            result[construct.kind, default: []].append(roots.map(\.text))
        }
        return result
    }

    private func delta(path: String, language: SourceLanguage, old: String, new: String) throws -> FunctionFlowDelta {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: language, text: old),
                new: SourceSnapshot(path: path, revision: target, language: language, text: new)
            )
        ]))
        return try XCTUnwrap(report.functionDeltas.first)
    }
}
