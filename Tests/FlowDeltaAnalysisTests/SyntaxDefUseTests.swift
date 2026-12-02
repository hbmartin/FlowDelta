import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaFlow
@testable import FlowDeltaParse
import XCTest

final class SyntaxDefUseTests: XCTestCase {
    func testPythonConditionalExpressionPreservesAlternativeReads() throws {
        let path = "conditional.py"
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let old = """
        def read(flag):
            x = 7
            return (x := 1) if flag else x
        """
        let new = old.replacingOccurrences(of: "x = 7", with: "x = 8")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: .python, text: old),
                new: SourceSnapshot(path: path, revision: target, language: .python, text: new)
            )
        ]))
        let function = try XCTUnwrap(report.functionDeltas.first)
        let initializer = try XCTUnwrap(function.nodes.first { $0.new?.label == "x = 8" })
        let returning = try XCTUnwrap(function.nodes.first { $0.new?.label.hasPrefix("return") == true })
        XCTAssertEqual(returning.state, .affected)
        XCTAssertTrue(returning.causality.contains { $0.basis == .data && $0.triggerID == initializer.id })
    }

    func testPythonConditionalWritesAreDefiniteOnlyAcrossBothArms() throws {
        let edges = try dataEdges(path: "conditional.py", language: .python, text: """
        def read(flag, seed):
            x = seed
            y = seed
            maybe = (x := 1) if flag else 0
            always = (y := 1) if flag else (y := 2)
            return x, y
        """)
        XCTAssertTrue(edges.contains { $0.matches("x", "x = seed", "return") })
        XCTAssertTrue(edges.contains { $0.matches("x", "maybe =", "return") })
        XCTAssertFalse(edges.contains { $0.matches("y", "y = seed", "return") })
        XCTAssertTrue(edges.contains { $0.matches("y", "always =", "return") })
    }

    func testPythonComprehensionFilterReadsBeforeTheElementWrites() throws {
        let edges = try dataEdges(path: "comprehension.py", language: .python, text: """
        def build(items, seed):
            value = seed
            result = [(value := n) for n in items if value > 0]
            return result
        """)
        XCTAssertTrue(edges.contains { $0.matches("value", "value = seed", "result =") })
        XCTAssertTrue(edges.contains { $0.matches("items", "Entry", "result =") })
        XCTAssertFalse(edges.contains { $0.symbol == "n" })
    }

    func testPythonExceptionAliasSurvivesNestedTryAndIsClearedOnExit() throws {
        let edges = try dataEdges(path: "handler.py", language: .python, text: """
        def caught(flag):
            try:
                work()
            except ValueError as error:
                try:
                    visit()
                finally:
                    finish()
                if flag:
                    return error
            outside(error)
        """)
        XCTAssertTrue(edges.contains { $0.matches("error", "except ValueError", "return error") })
        XCTAssertFalse(edges.contains { $0.symbol == "error" && $0.use.hasPrefix("outside(") })
    }

    func testGoLoopPostReadsTheBindingVisibleInTheHeader() throws {
        let edges = try dataEdges(path: "post.go", language: .go, text: """
        func run(x, n int) int {
            for ; n > 0; x++ {
                x := 3
                sink(x)
                n--
            }
            return x
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "loop") })
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "return x") })
        XCTAssertTrue(edges.contains { $0.matches("x", "loop", "return x") })
        XCTAssertTrue(edges.contains { $0.matches("x", "x := 3", "sink(x)") })
        XCTAssertFalse(edges.contains { $0.matches("x", "x := 3", "loop") })
    }

    func testEmptyGoRangeLoopPreservesBothPossibleProducers() throws {
        let edges = try dataEdges(path: "range.go", language: .go, text: """
        func empty(items []int) int {
            value := 7
            for _, value = range items {}
            return value
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("value", "value := 7", "return value") })
        XCTAssertTrue(edges.contains { $0.matches("value", "loop", "return value") })
    }

    func testLoopWritesOnlyReachPathsThatExecuteThem() throws {
        for (path, language, text) in [
            ("loop.py", SourceLanguage.python, """
            def total(items):
                value = 7
                for value in items:
                    print(value)
                return value
            """),
            ("loop.go", .go, """
            func total(items []int) int {
                value := 7
                for _, value = range items { println(value) }
                return value
            }
            """)
        ] {
            let base = RevisionIdentity("base")
            let target = RevisionIdentity("target")
            let comparison = RevisionComparison(base: base, target: target, files: [FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: language, text: text),
                new: SourceSnapshot(
                    path: path,
                    revision: target,
                    language: language,
                    text: text.replacingOccurrences(of: "7", with: "8")
                )
            )])
            let report = try FlowDeltaAnalyzer().analyze(comparison)
            let result = try XCTUnwrap(report.functionDeltas.first?.nodes.first { $0.new?.label == "return value" })
            XCTAssertEqual(result.state, .affected)
            XCTAssertTrue(result.causality.contains { $0.basis == .data })
        }
        let edges = try dataEdges(path: "post.go", language: .go, text: """
        func total(ok bool) int {
            value := 7
            for ; ok; value++ { break }
            return value
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("value", "value := 7", "return value") })
        XCTAssertFalse(edges.contains { $0.matches("value", "loop", "return value") })
    }

    func testPythonGeneratorPatternsImportsClassesAndExceptionLifetime() throws {
        let edges = try dataEdges(path: "bindings.py", language: .python, text: """
        def total(items, data, member):
            from collections import deque
            value = 0
            gen = ((value := n) for n in items)
            first = value
            eager = [(value := n) for n in items]
            class Child:
                value = member
            try:
                parse(data)
            except ValueError as error:
                print(error)
            print(error)
            code = 5
            match data:
                case {"code": code}:
                    return deque([code])
            return first, value, gen, eager, Child
        """)
        XCTAssertTrue(edges.contains { $0.matches("value", "value = 0", "first = value") })
        XCTAssertFalse(edges.contains { $0.matches("value", "gen =", "first = value") })
        XCTAssertTrue(edges.contains { $0.matches("value", "value = 0", "return first") })
        XCTAssertTrue(edges.contains { $0.matches("value", "eager =", "return first") })
        XCTAssertTrue(edges.contains { $0.matches("member", "Entry", "class Child") })
        XCTAssertTrue(edges.contains { $0.matches("deque", "from collections", "return deque") })
        XCTAssertTrue(edges.contains { $0.matches("code", "case", "return deque") })
        XCTAssertFalse(edges.contains { $0.matches("code", "code = 5", "return deque") })
        XCTAssertEqual(edges.count { $0.matches("error", "except", "print(error)") }, 1)
    }

    func testGoCaseBindingsClosureShadowingAndElidedMapKeys() throws {
        let edges = try dataEdges(path: "bindings.go", language: .go, text: """
        func example(data any, ch chan int, x int, k, j string) {
            switch value := data.(type) {
            case int: println(value)
            }
            select {
            case item := <-ch: println(item)
            }
            if x := 7; x > 0 { println(x) }
            first := func() int { var x = x; return x }
            second := func() int { { x := 3; println(x) }; return x }
            nested := map[string]map[string]int{k: {j: 1}}
            use(first, second, nested)
        }
        """)
        XCTAssertTrue(edges.contains { $0.matches("value", "case", "println(value)") })
        XCTAssertTrue(edges.contains { $0.matches("item", "item := <-ch", "println(item)") })
        XCTAssertFalse(edges.contains { $0.matches("x", "Entry", "if x := 7; x > 0") })
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "first :=") })
        XCTAssertTrue(edges.contains { $0.matches("x", "Entry", "second :=") })
        XCTAssertTrue(edges.contains { $0.matches("j", "Entry", "nested :=") })
    }

    func testPythonClassAndNestedPatternCapturesHaveCaseLocalProducers() throws {
        let edges = try dataEdges(path: "patterns.py", language: .python, text: """
        def names(data, Group, constants):
            match data:
                case Group(color=name):
                    return name
                case [*rest] as whole:
                    return rest, whole
                case constants.blank:
                    return None
            return data
        """)
        XCTAssertTrue(edges.contains { $0.matches("Group", "Entry", "case Group") })
        XCTAssertTrue(edges.contains { $0.matches("name", "case Group", "return name") })
        XCTAssertTrue(edges.contains { $0.matches("rest", "case [*rest]", "return rest") })
        XCTAssertTrue(edges.contains { $0.matches("whole", "case [*rest]", "return rest") })
        XCTAssertTrue(edges.contains { $0.matches("constants", "Entry", "case constants") })
    }

    func testPythonBindingRulesFollowAssignmentsLoopsAliasesAndScopes() throws {
        let edges = try dataEdges(path: "cart.py", language: .python, text: """
        def total(self, items, *args, scale=2, **kwargs):
            global counter
            count = 0
            for index, item in enumerate(items):
                count += item * scale
            with open(self.path) as handle:
                data = handle.read()
            try:
                value = int(data)
            except ValueError as error:
                value = len(error.args)
            if (size := len(args)) > 1:
                count = size
            squares = [n * n for n in items if n > count]
            report(key=count, other=value)
            counter = count
            print(counter)
            return squares, kwargs, f"{value}"
        """)
        for (symbol, definition, use) in [
            ("item", "loop for index, item", "count += item * scale"),
            ("count", "count = 0", "count += item * scale"),
            ("count", "count += item * scale", "squares = ["),
            ("scale", "Entry", "count += item * scale"),
            ("self", "Entry", "with open(self.path)"),
            ("data", "with open(self.path)", "value = int(data)"),
            ("error", "except ValueError as error", "value = len(error.args)"),
            ("args", "Entry", "if (size := len(args)) > 1"),
            ("size", "if (size := len(args)) > 1", "count = size"),
            ("items", "Entry", "squares = ["),
            ("value", "value = int(data)", "report(key=count, other=value)"),
            ("kwargs", "Entry", "return squares"),
            ("value", "value = len(error.args)", "return squares")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        let symbols = Set(edges.map(\.symbol))
        XCTAssertTrue(symbols.isDisjoint(with: ["counter", "n", "key", "other", "index", "handle"]), "\(symbols)")
    }

    func testGoBindingRulesFollowShortDeclarationsRangesHeadersAndClosures() throws {
        let edges = try dataEdges(path: "cart.go", language: .go, text: """
        func (c *Cart) Total(ctx context.Context, a, b int, xs ...int) (sum int, err error) {
            total, _ := c.compute(ctx)
            var x, y int = a, b
            for i, v := range xs {
                total += v * i
            }
            if n := len(xs); n > x {
                y = n
            }
            item := Item{Count: total, Name: y}
            fn := func(k int) int { inner := k + total; return inner }
            sum = fn(item.Count)
            switch z := x + y; z {
            case b:
                err = nil
            }
            return
        }
        """)
        for (symbol, definition, use) in [
            ("c", "Entry", "total, _ := c.compute(ctx)"),
            ("ctx", "Entry", "total, _ := c.compute(ctx)"),
            ("a", "Entry", "var x, y int = a, b"),
            ("b", "Entry", "case b"),
            ("xs", "Entry", "loop for i, v := range xs"),
            ("i", "loop for i, v := range xs", "total += v * i"),
            ("v", "loop for i, v := range xs", "total += v * i"),
            ("total", "total, _ := c.compute(ctx)", "total += v * i"),
            ("total", "total += v * i", "fn := func(k int)"),
            ("xs", "Entry", "if n := len(xs); n > x"),
            ("x", "var x, y int = a, b", "if n := len(xs); n > x"),
            ("n", "if n := len(xs); n > x", "y = n"),
            ("y", "y = n", "item := Item{"),
            ("item", "item := Item{", "sum = fn(item.Count)"),
            ("fn", "fn := func(k int)", "sum = fn(item.Count)"),
            ("y", "y = n", "switch z")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        let symbols = Set(edges.map(\.symbol))
        XCTAssertTrue(symbols.isDisjoint(with: ["_", "Count", "Name", "k", "inner", "int"]), "\(symbols)")
    }

    func testPythonScopesReadAndWriteTheEnclosingFunctionWhereTheLanguageSays() throws {
        let edges = try dataEdges(path: "scope.py", language: .python, function: "outer", text: """
        def outer(seed, xs, x):
            limit = 1
            def inner():
                global limit
                return limit
            fn = lambda value=seed: value
            same = [xs for xs in xs]
            items = [(last := n) for n in (x,)]
            x: int
            return limit, fn, same, items, last, x
        """)
        for (symbol, definition, use) in [
            ("limit", "limit = 1", "return limit"),
            ("seed", "Entry", "fn = lambda"),
            ("xs", "Entry", "same = ["),
            ("x", "Entry", "items = ["),
            ("last", "items = [", "return limit"),
            ("x", "Entry", "return limit")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        XCTAssertFalse(edges.contains { $0.matches("x", "x: int", "return") }, "An annotation alone writes nothing")
        let symbols = Set(edges.map(\.symbol))
        XCTAssertTrue(symbols.isDisjoint(with: ["value", "n"]), "\(symbols)")
    }

    func testGoReadsNamedResultsMapKeysAndCapturesBeforeALocalDeclaration() throws {
        let edges = try dataEdges(path: "scope.go", language: .go, text: """
        func outer(x int, k string) (n int) {
            n = 7
            counts := map[string]int{k: 1}
            point := Point{X: x}
            fn := func() int { x := x + 1; return x }
            use(counts, point, fn)
            return
        }
        """)
        for (symbol, definition, use) in [
            ("n", "n = 7", "return"),
            ("k", "Entry", "counts := map"),
            ("x", "Entry", "point := Point"),
            ("x", "Entry", "fn := func()")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        XCTAssertFalse(edges.contains { $0.symbol == "X" }, "A struct field label is not a variable")
    }

    func testGoDeclarationsInAHeaderOrBlockEndWithIt() throws {
        let edges = try dataEdges(path: "shadow.go", language: .go, text: """
        func pick(x int, ok bool) int {
            if x := 1; x > 0 {
                first(x)
            }
            if ok {
                x := 2
                second(x)
            }
            for i := 0; i < 3; i++ {
                x := i
                third(x)
            }
            switch x := 4; x {
            case 4:
                fourth(x)
            }
            if ok {
                x = 5
            }
            return x
        }
        """)
        for (symbol, definition, use) in [
            ("x", "if x := 1; x > 0", "first(x)"),
            ("x", "x := 2", "second(x)"),
            ("x", "x := i", "third(x)"),
            ("x", "switch x", "fourth(x)"),
            ("x", "Entry", "return x"),
            ("x", "x = 5", "return x")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        for definition in ["if x := 1; x > 0", "x := 2", "x := i", "switch x", "loop"] {
            XCTAssertFalse(
                edges.contains { $0.matches("x", definition, "return x") },
                "The x declared at \(definition) ends with its statement or block"
            )
        }
        XCTAssertFalse(edges.contains { $0.matches("i", "loop", "return x") })
    }

    func testPythonNestedDefinitionsReadTheirDecoratorsDefaultsAndBasesWhenDefined() throws {
        let edges = try dataEdges(path: "nested.py", language: .python, function: "outer", text: """
        def outer(seed, base, deco):
            @deco
            def inner(x=seed, *, y: int = 2):
                return x + y + hidden
            class Child(base, metaclass=deco):
                pass
            return inner, Child
        """)
        for (symbol, definition, use) in [
            ("deco", "Entry", "@deco"),
            ("seed", "Entry", "@deco"),
            ("base", "Entry", "class Child"),
            ("deco", "Entry", "class Child"),
            ("inner", "@deco", "return inner"),
            ("Child", "class Child", "return inner")
        ] {
            XCTAssertTrue(edges.contains { $0.matches(symbol, definition, use) }, "\(symbol): \(definition) → \(use)")
        }
        let symbols = Set(edges.map(\.symbol))
        XCTAssertTrue(symbols.isDisjoint(with: ["x", "y", "int", "hidden", "metaclass"]), "\(symbols)")
    }

    func testGoArrayAndSliceKeysAreEvaluatedIndexes() throws {
        let edges = try dataEdges(path: "keys.go", language: .go, text: """
        func table() int {
            const k = 2
            a := []int{k: 1}
            b := [4]int{k: 1}
            c := [...]int{k: 1}
            p := Point{k: 1}
            return len(a) + len(b) + len(c) + p.k
        }
        """)
        for use in ["a := []int", "b := [4]int", "c := [...]int"] {
            XCTAssertTrue(edges.contains { $0.matches("k", "const k = 2", use) }, use)
        }
        XCTAssertFalse(edges.contains { $0.matches("k", "const k = 2", "p := Point") }, "A struct field label")
    }

    func testGoParameterNamesFallBackToTheDeclarationWithoutSyntaxMetadata() throws {
        func edges(_ text: String) throws -> [DataFlowEdge] {
            let snapshot = SourceSnapshot(path: "a.go", revision: RevisionIdentity("r"), language: .go, text: text)
            let parsed = try XCTUnwrap(
                SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot)).first { $0.kind != .type }
            )
            let entity = SourceEntity(
                id: parsed.id,
                kind: parsed.kind,
                name: parsed.name,
                qualifiedName: parsed.qualifiedName,
                path: parsed.path,
                range: parsed.range,
                body: parsed.body
            )
            let graph = try SourceControlFlowBuilder().build(for: entity, language: .go)
            return try XCTUnwrap(DefUseBuilder().build(for: entity, graph: graph, language: .go)).edges
        }
        let named = try edges("func scale(n int, a, b float64) float64 {\n\treturn float64(n) * a * b\n}\n")
        XCTAssertEqual(Set(named.map(\.symbol)), ["n", "a", "b"])
        let unnamed = try edges("func scale(int, float64) float64 {\n\treturn 1\n}\n")
        XCTAssertTrue(unnamed.isEmpty, "Unnamed Go parameters are types")
    }

    func testParameterNamesComeFromTheDeclarationForPythonAndGo() throws {
        func parameters(_ text: String, _ path: String, _ language: SourceLanguage) throws -> [String]? {
            let snapshot = SourceSnapshot(path: path, revision: RevisionIdentity("r"), language: language, text: text)
            let tree = try SourceSyntaxParser().parse(snapshot)
            return SourceEntityExtractor().entities(in: tree).first { $0.kind != .type }?.parameterNames
        }
        XCTAssertEqual(
            try parameters("def run(self, a: int, *rest, b=1, c: str = \"\", **options):\n    pass\n", "a.py", .python),
            ["self", "a", "rest", "b", "c", "options"]
        )
        XCTAssertEqual(
            try parameters(
                "func (s *Server) Serve(ctx context.Context, a, b int, rest ...string) (n int, err error) {\n}\n",
                "a.go",
                .go
            ),
            ["s", "ctx", "a", "b", "rest", "n", "err"]
        )
        XCTAssertEqual(try parameters("func run(int, string) {\n}\n", "a.go", .go), [])
        XCTAssertEqual(try parameters("func (_ Server) Run(_ int) {\n}\n", "a.go", .go), [])
        XCTAssertNil(try parameters("func run(a: Int) {\n}\n", "a.swift", .swift))
        XCTAssertNil(LanguageProfile.profile(for: .typescript).binding)
    }
}

extension SyntaxDefUseTests {
    func testPythonConditionalHeadersAndContinuationsReadIncomingValues() throws {
        let edges = try dataEdges(path: "headers.py", language: .python, text: """
        def read(flag, other):
            a = 7
            b = 8
            c = 9
            d = 10
            if (a := 1) if flag else a:
                handle(a)
            elif other:
                miss()
            elif (b := 1) if flag else b:
                handle(b)
            else:
                miss()
            while (c := 1) if flag else c:
                handle(c)
                break
            return (d := 1) \\
                if flag else d
        """)
        XCTAssertTrue(edges.contains { $0.matches("a", "a = 7", "if (a :=") })
        XCTAssertTrue(edges.contains { $0.matches("b", "b = 8", "elif (b :=") })
        XCTAssertTrue(edges.contains { $0.matches("c", "c = 9", "loop while (c :=") })
        XCTAssertTrue(edges.contains { $0.matches("d", "d = 10", "return") })
        XCTAssertTrue(edges.contains { $0.matches("b", "elif (b :=", "handle(b)") })
    }

    func testPythonExceptionGroupAliasesStayInsideTheirOwnHandlers() throws {
        let edges = try dataEdges(path: "groups.py", language: .python, text: """
        def caught():
            try:
                raise get_group()
            except* ValueError as errors:
                marker = 1
                try:
                    visit(errors)
                finally:
                    finish()
                print(errors)
            except* TypeError as types:
                print(types, marker)
                outside(errors)
            outside(errors, types)
        """)
        XCTAssertTrue(edges.contains { $0.matches("errors", "except* ValueError", "visit(errors)") })
        XCTAssertTrue(edges.contains { $0.matches("errors", "except* ValueError", "print(errors)") })
        XCTAssertTrue(edges.contains { $0.matches("types", "except* TypeError", "print(types") })
        XCTAssertTrue(edges.contains { $0.matches("marker", "marker = 1", "print(types") })
        XCTAssertFalse(edges.contains { ["errors", "types"].contains($0.symbol) && $0.use.hasPrefix("outside(") })
    }

    func testPythonPatternsAndComprehensionTargetsReadTheirOperands() throws {
        let edges = try dataEdges(path: "targets.py", language: .python, text: """
        def read(seed, pairs, table, value):
            k = seed
            mod = seed
            Group = seed
            Color = seed
            RED = seed
            result = [v for d in table for v, d[k] in pairs]
            match value:
                case mod.Group(v):
                    use(v)
                case {Color.RED: v}:
                    use(v)
                case Group(v):
                    use(v)
            return result
        """)
        XCTAssertTrue(edges.contains { $0.matches("k", "k = seed", "result =") })
        XCTAssertTrue(edges.contains { $0.matches("table", "Entry", "result =") })
        XCTAssertTrue(edges.contains { $0.matches("pairs", "Entry", "result =") })
        XCTAssertFalse(edges.contains { ["d", "v"].contains($0.symbol) && $0.use.hasPrefix("result =") })
        XCTAssertTrue(edges.contains { $0.matches("mod", "mod =", "case mod.Group") })
        XCTAssertTrue(edges.contains { $0.matches("Color", "Color =", "case {Color.RED") })
        XCTAssertTrue(edges.contains { $0.matches("Group", "Group =", "case Group") })
        XCTAssertFalse(edges.contains { $0.matches("Group", "Group =", "case mod.Group") || $0.symbol == "RED" })
    }
}

extension SyntaxDefUseTests {
    struct Edge {
        let symbol: String
        let definition: String
        let use: String

        func matches(_ symbol: String, _ definition: String, _ use: String) -> Bool {
            self.symbol == symbol && self.definition.hasPrefix(definition) && self.use.hasPrefix(use)
        }
    }

    func dataEdges(
        path: String,
        language: SourceLanguage,
        function name: String? = nil,
        text: String
    ) throws -> [Edge] {
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: RevisionIdentity("base"),
            target: target,
            files: [FileComparison(
                old: nil,
                new: SourceSnapshot(path: path, revision: target, language: language, text: text)
            )]
        ))
        let function = try XCTUnwrap(report.functionDeltas.first { delta in
            name.map { delta.entityChange.new?.name == $0 } ?? true
        })
        let graph = try XCTUnwrap(function.dataFlow?.newGraph)
        let flow = try XCTUnwrap(function.newGraph)
        let labels = Dictionary(uniqueKeysWithValues: flow.nodes.map { (
            $0.id,
            $0.label.replacingOccurrences(of: "\n", with: " ")
        ) })
        return graph.edges.map { Edge(
            symbol: $0.symbol,
            definition: labels[$0.definition] ?? "",
            use: labels[$0.use] ?? ""
        ) }
    }
}
