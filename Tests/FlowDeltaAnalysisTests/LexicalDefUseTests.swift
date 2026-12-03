import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Def-use for Swift, TypeScript and JavaScript, read from identifier leaves instead of source text.
final class LexicalDefUseTests: XCTestCase {
    func testScriptCompoundAssignmentReadsTheOldTargetBeforeEvaluatingTheRightSide() throws {
        let edges = try edges(path: "run.js", language: .javascript, text: """
        function run(x) {
          x += (x = 10);
          return x;
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "x +=") })
        XCTAssertTrue(edges.contains { $0.matches("x", "x +=", "return x") })
    }

    func testNestedConditionalWritesAndBlockBindingsPreserveCaptures() throws {
        let edges = try edges(path: "run.ts", language: .typescript, text: """
        function run(flag: boolean, x: number, y: number) {
          const read = () => {
            if (flag) x = 1;
            if (flag) { let y = 2; consume(y); }
            return x + y;
          };
          return read();
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "const read") })
        XCTAssertTrue(edges.contains { $0.matches("y", "Entry", "const read") })
    }

    func testArgumentLabelsMembersKeysAndTypesAreNotUses() throws {
        let swift = try edges(path: "run.swift", language: .swift, text: """
        func run(branch: Int) {
            let label = branch * 2
            let count = branch
            let size = branch
            let Shape = branch
            append(label: branch)
            report(items.count, Box(size: 1), (count: 1, other: 2), .size)
            let typed: Shape? = nil
            append(source: label)
        }
        """)
        XCTAssertTrue(swift.contains { $0.matches("label", "let label", "append(source: label)") })
        XCTAssertFalse(swift.contains { $0.use.hasPrefix("append(label:") && $0.symbol == "label" })
        XCTAssertFalse(swift.contains { ["count", "size"].contains($0.symbol) && $0.use.hasPrefix("report(") })
        XCTAssertFalse(swift.contains { $0.symbol == "Shape" })

        let script = try edges(path: "run.ts", language: .typescript, text: """
        function run(seed: number) {
          let total = seed;
          let key = seed;
          let Shape = seed;
          send(item.total, { key: 1, [key]: 2 });
          const typed: Shape = make();
          return { total };
        }
        """)
        XCTAssertFalse(script.contains { $0.symbol == "total" && $0.use.hasPrefix("send(") })
        XCTAssertTrue(script.contains { $0.matches("key", "let key", "send(") }, "A computed key is read")
        XCTAssertTrue(script.contains { $0.matches("total", "let total", "return { total }") })
        XCTAssertFalse(script.contains { $0.symbol == "Shape" })
    }

    func testDecisionCaseAndCatchNodesReadOnlyTheirHeaders() throws {
        let swift = try edges(path: "run.swift", language: .swift, text: """
        func run(value: Int?, total: Int, limit: Int) throws {
            switch value {
            case let .some(z) where z > limit:
                use(total)
            default:
                break
            }
            do {
                try work()
            } catch let error as RunError where error.code > limit {
                log(error, total)
            } catch {
                log(error)
            }
        }
        """)
        XCTAssertTrue(swift.contains { $0.matches("value", "Entry", "switch value") })
        XCTAssertTrue(swift.contains { $0.matches("limit", "Entry", "case let .some(z)") })
        XCTAssertTrue(swift.contains { $0.matches("limit", "Entry", "catch let error") })
        XCTAssertTrue(swift.contains { $0.matches("error", "catch let error", "log(error, total)") })
        XCTAssertTrue(swift.contains { $0.matches("error", "catch", "log(error)") })
        let totalReaders = Set(swift.filter { $0.symbol == "total" }.map(\.use))
        XCTAssertEqual(totalReaders, ["use(total)", "log(error, total)"])
        XCTAssertFalse(swift.contains { $0.symbol == "some" || $0.symbol == "RunError" })
    }

    func testSwiftBindingsDefineTheirNames() throws {
        let edges = try edges(path: "run.swift", language: .swift, text: """
        func run(items: [Int?], key: String, cache: [String: Int], limit: Int) {
            if let value = cache[key], value > limit { use(value) }
            guard let first = items.first else { return }
            for case let .some(item) in items where item > limit { use(item, first) }
            let (low, high) = bounds(items)
            var total = low
            total += high
            use(total)
        }
        """)
        for (symbol, definition, use) in [
            ("cache", "Entry", "if let value = cache[key]"),
            ("key", "Entry", "if let value = cache[key]"),
            ("value", "if let value", "use(value)"),
            ("first", "guard let first", "use(item, first)"),
            ("items", "Entry", "for items"),
            ("limit", "Entry", "for items"),
            ("item", "for items", "use(item, first)"),
            ("low", "let (low, high)", "var total = low"),
            ("high", "let (low, high)", "total += high"),
            ("total", "var total", "total += high"),
            ("total", "total += high", "use(total)")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        XCTAssertFalse(edges.contains { $0.matches("total", "var total", "use(total)") }, "`+=` replaces total")
        XCTAssertFalse(edges.contains { $0.symbol == "some" })
    }

    func testShorthandOptionalBindingsReadTheOptional() throws {
        let edges = try edges(path: "run.swift", language: .swift, text: """
        func run(value: Int?) {
            if let value { use(value) }
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("value", "Entry", "if let value") })
        XCTAssertTrue(edges.contains { $0.matches("value", "if let value", "use(value)") })
    }

    func testScriptBindingsDefineTheirNames() throws {
        let edges = try edges(path: "run.js", language: .javascript, text: """
        function run(pair, list) {
          const { a, b: renamed, ...rest } = pair;
          let [first, , third = a] = list;
          let p = 1, q = 2;
          [p, q] = [q, p];
          for (let i = 0; i < first; i++) { use(i); }
          try { work(); } catch (error) { use(error); }
          return a + renamed + rest + third + p + q;
        }
        """)
        for (symbol, definition, use) in [
            ("pair", "Entry", "const { a, b: renamed"),
            ("a", "const { a", "let [first"),
            ("renamed", "const { a", "return a +"),
            ("rest", "const { a", "return a +"),
            ("third", "let [first", "return a +"),
            ("p", "let p = 1", "[p, q] = [q, p]"),
            ("p", "[p, q] = [q, p]", "return a +"),
            ("first", "let [first", "loop for (let i = 0"),
            ("i", "loop for (let i = 0", "use(i)"),
            ("error", "catch (error)", "use(error)")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        XCTAssertFalse(edges.contains { $0.symbol == "b" })
        XCTAssertFalse(edges.contains { $0.matches("p", "let p = 1", "return a +") })
    }

    func testClosuresReadWhatTheyCaptureAndMayAssignIt() throws {
        let fixtures: [(String, SourceLanguage, String)] = [
            ("run.swift", .swift, """
            func run(items: [Int], k: Int) -> Int {
                var total = 0
                items.forEach { item in total += item * k }
                let scaled = items.map { $0 * k }
                return total + scaled.count
            }
            """),
            ("run.ts", .typescript, """
            function run(items: number[], k: number): number {
              let total = 0;
              items.forEach((item: number) => { total += item * k; });
              const scaled = items.map(function (x) { return x * k; });
              return total + scaled.length;
            }
            """)
        ]
        for (path, language, text) in fixtures {
            let edges = try edges(path: path, language: language, text: text)
            let declaration = language == .swift ? "var total = 0" : "let total = 0"
            let scaled = language == .swift ? "let scaled" : "const scaled"
            XCTAssertTrue(edges.contains { $0.matches("k", "Entry", "items.forEach") }, path)
            XCTAssertTrue(edges.contains { $0.matches("total", declaration, "items.forEach") }, path)
            XCTAssertTrue(edges.contains { $0.matches("total", "items.forEach", "return total") }, path)
            XCTAssertTrue(edges.contains { $0.matches("total", declaration, "return total") }, "may assign: \(path)")
            XCTAssertTrue(edges.contains { $0.matches("k", "Entry", scaled) }, path)
            XCTAssertFalse(edges.contains { ["item", "x", "$0"].contains($0.symbol) }, path)
        }
    }

    func testDeferRegistrationReadsNothingAndItsCopiesReadTheBody() throws {
        let edges = try edges(path: "run.swift", language: .swift, text: """
        func run(total: Int) {
            defer { log(total) }
            work()
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("total", "Entry", "defer defer { log(total) }") })
        XCTAssertFalse(edges.contains { $0.use.hasPrefix("register") })
    }

    func testCStyleLoopInitializerRunsOnceAndUpdatesRunOnTheBackEdge() throws {
        for language in [SourceLanguage.typescript, .javascript] {
            let updated = try edges(path: "run.ts", language: language, text: """
            function run(n, skip) {
              for (let i = 0; i < n; i++) { if (skip) i += 2; }
            }
            """)
            let header = "loop for (let i = 0; i < n; i++)"
            XCTAssertTrue(updated.contains { $0.matches("i", "i += 2;", header) }, "The update reads the body's write")
            XCTAssertTrue(updated.contains { $0.matches("i", header, "i += 2;") })

            let text = """
            function run(n, skip) {
              for (let i = 0; i < n;) { if (skip) i += 2; }
            }
            """
            let unupdated = try edges(path: "run.ts", language: language, text: text)
            XCTAssertTrue(unupdated.contains { $0.matches("i", "i += 2;", "loop for (let i = 0; i < n;)") })
            let kills = try XCTUnwrap(BuiltGraph(path: "run.ts", language: language, text: text).dataGraph?.kills)
            XCTAssertEqual(kills.count, 1, "The initializer runs once, so only `i += 2` kills: \(kills)")
        }
    }

    func testNestedDeclarationsReadWhatTheyCapture() throws {
        let swift = try edges(path: "run.swift", language: .swift, text: """
        func run(items: [Int]) -> Int {
            var total = 0
            func add(_ x: Int, by k: Int = 1) { total += x * k }
            for item in items { add(item) }
            return total
        }
        """)
        XCTAssertTrue(swift.contains { $0.matches("total", "var total = 0", "func add") })
        XCTAssertTrue(swift.contains { $0.matches("total", "func add", "return total") }, "`add` may assign total")
        XCTAssertTrue(swift.contains { $0.matches("total", "var total = 0", "return total") })
        XCTAssertFalse(swift.contains { ["x", "k"].contains($0.symbol) })

        let script = try edges(path: "run.js", language: .javascript, text: """
        function run(k, base) {
          const C = class Named extends base { f = k; m() { return Named; } };
          function helper() { return k + 1; }
          class Local { m() { return k; } }
          return [C, helper, Local];
        }
        """)
        XCTAssertTrue(script.contains { $0.matches("k", "Entry", "const C = class") })
        XCTAssertTrue(script.contains { $0.matches("base", "Entry", "const C = class") })
        XCTAssertTrue(script.contains { $0.matches("k", "Entry", "function helper()") })
        XCTAssertTrue(script.contains { $0.matches("k", "Entry", "class Local") })
        XCTAssertFalse(script.contains { $0.symbol == "Named" }, "A class expression's name is its own")
    }

    func testSignaturesWithoutBodiesReadNothing() throws {
        let edges = try edges(path: "run.ts", language: .typescript, text: """
        function run(x: number, k: string) {
          abstract class Base {
            abstract m(x: string): void;
            n(k: string): void;
            n(k: string, extra?: number): void { use(extra); }
            [x: string]: any;
          }
          function helper(x: string): void;
          function helper(x: string | number): void {}
          return x + k;
        }
        """)
        XCTAssertFalse(edges.contains { $0.use.hasPrefix("abstract class Base") }, "\(edges.map(\.use))")
        XCTAssertFalse(edges.contains { $0.use.hasPrefix("function helper") }, "\(edges.map(\.use))")
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "return x + k") })
    }

    func testLogicalAndShortCircuitAssignmentsMayNotWrite() throws {
        let built = try BuiltGraph(path: "run.ts", language: .typescript, text: """
        function run(a, c) {
          let x = f();
          x ??= g();
          a && (x = 1);
          use(x);
          y = c ? (x = 3) : (x = 4);
          use(x, 2);
        }
        """)
        let edges = try edges(in: built)
        for (definition, use) in [
            ("let x = f();", "x ??= g();"),
            ("let x = f();", "use(x);"),
            ("x ??= g();", "use(x);"),
            ("a && (x = 1);", "use(x);"),
            ("y = c ?", "use(x, 2);")
        ] {
            XCTAssertTrue(edges.contains { $0.matches("x", definition, use) }, "\(definition) → \(use)")
        }
        XCTAssertFalse(edges.contains { $0.matches("x", "let x = f();", "use(x, 2);") }, "Both arms assign x")
        let labels = Dictionary(uniqueKeysWithValues: built.graph.nodes.map { ($0.id, $0.label) })
        let killers = try XCTUnwrap(built.dataGraph?.kills).map { labels[$0.killer] ?? "?" }
        XCTAssertEqual(Set(killers), ["y = c ? (x = 3) : (x = 4);"])
    }

    // MARK: Helpers

    private func edges(in built: BuiltGraph) throws -> [Edge] {
        let labels = Dictionary(uniqueKeysWithValues: built.graph.nodes.map { ($0.id, $0.label) })
        return try XCTUnwrap(built.dataGraph).edges.map { edge in
            Edge(symbol: edge.symbol, definition: labels[edge.definition] ?? "?", use: labels[edge.use] ?? "?")
        }
    }

    private struct Edge {
        let symbol: String
        let definition: String
        let use: String

        func matches(_ symbol: String, _ definition: String, _ use: String) -> Bool {
            self.symbol == symbol && self.definition.hasPrefix(definition) && self.use.hasPrefix(use)
        }
    }

    private func edges(path: String, language: SourceLanguage, text: String) throws -> [Edge] {
        let analysis = try SourceAnalyzer().analyze(SourceSnapshot(
            path: path,
            revision: RevisionIdentity("r"),
            language: language,
            text: text
        ))
        let entity = try XCTUnwrap(analysis.entities.first { analysis.graphs[$0.id] != nil })
        let graph = try XCTUnwrap(analysis.graphs[entity.id])
        let data = try XCTUnwrap(analysis.dataGraphs[entity.id])
        let labels = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.label) })
        return data.edges.map { edge in
            Edge(symbol: edge.symbol, definition: labels[edge.definition] ?? "?", use: labels[edge.use] ?? "?")
        }
    }
}
