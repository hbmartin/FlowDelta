@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// A consistent rename of a body's locals is a rewrite that keeps its data edges; anything that could change what a
/// name refers to is not.
final class LocalRenameTests: XCTestCase {
    func testAConsistentRenameIsARewriteThatKeepsItsDataEdges() throws {
        let samples: [(RewriteSample, String, String, [String: String])] = [
            (
                .swift,
                """
                func summarize(values: [Int], limit: Int) -> String {
                    let size = values.count
                    let label = "items: " + String(size)
                    if size > limit {
                        return label + " (over limit)"
                    }
                    return label
                }
                """,
                "size",
                ["size": "itemCount"]
            ),
            (
                .python,
                """
                def summarize(rows, threshold):
                    result = []
                    for row in rows:
                        if row.score > threshold:
                            result.append(row.name)
                    return ", ".join(result)
                """,
                "result",
                ["result": "names"]
            ),
            (
                .javascript,
                """
                function total(items) {
                  let sum = 0;
                  for (const item of items) {
                    sum += item.price;
                  }
                  return sum;
                }
                """,
                "sum",
                ["sum": "acc"]
            ),
            (
                .go,
                "package run\n\nfunc Total(items []Item) int {\n\tn := 0\n\tfor _, it := range items {\n"
                    + "\t\tn += it.Price\n\t}\n\treturn n\n}\n",
                "n",
                ["n": "count"]
            )
        ]
        for (language, old, name, expected) in samples {
            let new = renamed(old, name, to: expected[name] ?? name)
            let function = try analyze(old, new, language)
            XCTAssertEqual(renames(in: function), expected, "\(language)")
            let changed = function.nodes.filter { $0.state != .retained && $0.state != .affected }
            XCTAssertFalse(changed.isEmpty, "\(language)")
            XCTAssertTrue(changed.allSatisfy { $0.state == .modified && $0.noise == .rewrite }, "\(language)")
            XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite, "\(language)")
            XCTAssertTrue(try XCTUnwrap(function.dataFlow).edges.allSatisfy { $0.state == .retained }, "\(language)")
            XCTAssertFalse(
                function.nodes.contains { $0.causality.contains { $0.basis == .data } },
                "\(language): a renamed definition affects nothing"
            )
        }
    }

    /// Two edges between the same statements pair by their renamed symbols, not by their old ones.
    func testDataEdgesBetweenTheSameStatementsPairThroughTheRenames() throws {
        let old = "package run\n\nfunc run() int {\n\ta, b := f()\n\treturn g(a, b)\n}\n"
        let new = "package run\n\nfunc run() int {\n\ty, x := f()\n\treturn g(y, x)\n}\n"
        let function = try analyze(old, new, .go)
        XCTAssertEqual(renames(in: function), ["a": "y", "b": "x"])
        let edges = try XCTUnwrap(function.dataFlow).edges
        XCTAssertEqual(
            edges.map { "\($0.state) \($0.old?.symbol ?? "-") \($0.new?.symbol ?? "-")" }.sorted(),
            ["retained a y", "retained b x"]
        )
    }

    func testLoopAndBlockLocalsRenameToo() throws {
        let old = "package run\n\nfunc Total(items []Item) int {\n\tn := 0\n\tfor _, it := range items {\n"
            + "\t\tn += it.Price\n\t}\n\treturn n\n}\n"
        let new = renamed(old, "it", to: "item")
        let function = try analyze(old, new, .go)
        XCTAssertEqual(renames(in: function), ["it": "item"])
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)
    }

    func testTwoLocalsRenamedToOneNameAreNotARename() throws {
        let old = """
        func pick(ok: Bool) -> Int {
            if ok {
                let first = 1
                return first
            } else {
                let second = 2
                return second
            }
        }
        """
        let new = renamed(renamed(old, "first", to: "value"), "second", to: "value")
        let function = try analyze(old, new, .swift)
        XCTAssertEqual(renames(in: function), [:])
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testANewNameAlreadyInUseIsNotARename() throws {
        let old = """
        func measure(values: [Int]) -> Int {
            let size = values.count
            return size + count
        }
        """
        let new = """
        func measure(values: [Int]) -> Int {
            let count = values.count
            return count + count
        }
        """
        let function = try analyze(old, new, .swift)
        XCTAssertEqual(renames(in: function), [:])
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testAUseBeyondTheDeclarationsReachIsNotARename() throws {
        let old = """
        func measure() -> Int {
            do {
                let count = 1
                use(count)
            }
            return count
        }
        """
        let function = try analyze(old, renamed(old, "count", to: "total"), .swift)
        XCTAssertEqual(renames(in: function), [:], "the last `count` is a property, and so is `total`")
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testAParameterNameIsNotARename() throws {
        let old = "func measure(limit: Int) -> Int {\n    let size = 3\n    return size\n}\n"
        let function = try analyze(old, renamed(old, "size", to: "limit"), .swift)
        XCTAssertEqual(renames(in: function), [:])
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testAGlobalNameIsNotARename() throws {
        let old = "def bump():\n    global total\n    total = 1\n    return total\n"
        let function = try analyze(old, renamed(old, "total", to: "count"), .python)
        XCTAssertEqual(renames(in: function), [:])
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testLabelsAndMembersKeepTheirNames() throws {
        let old = """
        func report(items: [Int]) -> Int {
            let count = items.count
            record(count: count)
            return count
        }
        """
        let new = """
        func report(items: [Int]) -> Int {
            let n = items.count
            record(count: n)
            return n
        }
        """
        let function = try analyze(old, new, .swift)
        XCTAssertEqual(renames(in: function), ["count": "n"])
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)

        let relabeled = try analyze(old, renamed(old, "count", to: "n"), .swift)
        let call = try XCTUnwrap(relabeled.nodes.first { $0.new?.label == "record(n: n)" })
        XCTAssertNil(call.noise, "an argument label is part of the call")
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: relabeled))
    }

    func testAShorthandPropertyKeepsItsKey() throws {
        let old = "function measure(a) {\n  const size = a.length;\n  return { size };\n}\n"
        let function = try analyze(old, renamed(old, "size", to: "count"), .javascript)
        let result = try XCTUnwrap(function.nodes.first { $0.new?.label.hasPrefix("return") == true })
        XCTAssertEqual(result.state, .modified)
        XCTAssertNil(result.noise, "`{ count }` has a different key")
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    // MARK: Names and their reach

    /// A struct literal's key names a field, so renaming the local beside it changes which field is set.
    func testAGoLiteralKeyIsNotALocal() throws {
        let old = "package run\n\nfunc run(a int) Range {\n\tlo := a\n\treturn Range{lo: lo}\n}\n"
        let function = try analyze(old, renamed(old, "lo", to: "hi"), .go)
        let result = try XCTUnwrap(function.nodes.first { $0.new?.label.hasPrefix("return") == true })
        XCTAssertNil(result.noise, "`Range{hi: hi}` sets another field")
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testAShorthandPropertyIsAUseOfItsLocal() throws {
        let old = "function run(a) {\n  const t = a.b;\n  return [t, { t }];\n}\n"
        let new = "function run(a) {\n  return [a.b, { t }];\n}\n"
        let function = try analyze(old, new, .javascript)
        XCTAssertFalse(function.nodes.contains { $0.noise == .rewrite }, "`{ t }` reads t too")
    }

    /// An `if let` binding does not reach its `else`, a `guard let` binding does not reach the guard's own `else`,
    /// and a `case let` binding does not reach its initializer: the `a` there is another variable.
    func testASwiftConditionalBindingReachesOnlyWhereItHolds() throws {
        let samples = [
            "func run(v: Int?) -> Int {\n    if let a = v {\n        return a\n    } else {\n        return a\n"
                + "    }\n}\n",
            "func run(v: Int?) -> Int {\n    guard let a = v else {\n        return a\n    }\n    return a\n}\n",
            "func run() -> Int {\n    if case let .some(a) = a {\n        return a\n    }\n    return 0\n}\n"
        ]
        for old in samples {
            let function = try analyze(old, renamed(old, "a", to: "b"), .swift)
            XCTAssertEqual(renames(in: function), [:], old)
            XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function), old)
        }
        let pattern = "func run(v: Int?) -> Int {\n    if case let .some(a) = v {\n        return a\n    }\n"
            + "    return 0\n}\n"
        let function = try analyze(pattern, renamed(pattern, "a", to: "b"), .swift)
        XCTAssertEqual(renames(in: function), ["a": "b"], "a case pattern binds its names")
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)
    }

    /// Swift's `String` equality is canonical equivalence, but a literal's scalars are its value.
    /// A Rust local renames through each construct that binds one: `let`, `if let`, `for`, a match arm and both
    /// forms of closure parameter.
    func testRustLocalsRenameThroughEachBindingConstruct() throws {
        let old = """
        fn summarize(values: &[u8], limit: u8) -> u8 {
            let size = values.len() as u8;
            if let Some(top) = values.first() {
                return top + size;
            }
            for item in values {
                if *item > limit {
                    return size;
                }
            }
            let pick = |v: u8| v + size;
            let bump = |w| w + 1;
            match limit {
                n if n > size => pick(bump(n)),
                _ => size,
            }
        }
        """
        for (name, replacement) in [
            ("size", "count"), ("top", "head"), ("item", "entry"), ("v", "value"), ("w", "x"), ("n", "m")
        ] {
            let function = try analyze(old, renamed(old, name, to: replacement), .rust)
            XCTAssertEqual(renames(in: function), [name: replacement], name)
            XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite, name)
        }
    }

    /// A raw identifier `r#type` names `type`, so renaming it to another name is a rename of `type`.
    func testARustRawIdentifierRenamesByItsName() throws {
        let old = "fn run(values: &[u8]) -> usize {\n    let r#type = values.len();\n    r#type + 1\n}\n"
        let new = old.replacingOccurrences(of: "r#type", with: "kind")
        let function = try analyze(old, new, .rust)
        XCTAssertEqual(renames(in: function), ["type": "kind"])
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)
    }

    /// An `if let` binding does not reach its `else`, where the same name is another variable, and a format
    /// string's `{count}` already uses the name a rename would take.
    func testRustBindingsReachOnlyWhereTheyHoldAndFormatStringsHoldNames() throws {
        let conditional = """
        fn run(v: Option<u8>, a: u8) -> u8 {
            if let Some(a) = v {
                return a;
            } else {
                return a;
            }
        }
        """
        let shadowed = try analyze(conditional, renamed(conditional, "a", to: "b"), .rust)
        XCTAssertEqual(renames(in: shadowed), [:])

        let old = """
        fn run(values: &[u8]) -> usize {
            let size = values.len();
            println!("{count}");
            size
        }
        """
        let function = try analyze(old, renamed(old, "size", to: "count"), .rust)
        XCTAssertEqual(renames(in: function), [:])
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    func testLiteralsCompareByScalars() throws {
        let old = "def run(a):\n    label = a\n    return label + \"\u{E9}\"\n"
        let new = "def run(a):\n    name = a\n    return name + \"e\u{301}\"\n"
        let function = try analyze(old, new, .python)
        let result = try XCTUnwrap(function.nodes.first { $0.new?.label.hasPrefix("return") == true })
        XCTAssertNil(result.noise)
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function))
    }

    /// Python reads identifiers in NFKC, so `ﬁle` is `file`; Swift reads `` `y` `` as `y`.
    func testNamesCompareAsTheLanguageReadsThem() throws {
        let python = "def run(a):\n    x = a\n    return x + file\n"
        let ligature = try analyze(python, renamed(python, "x", to: "\u{FB01}le"), .python)
        XCTAssertEqual(renames(in: ligature), [:], "the new name is the global's")
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: ligature))
        let swift = "func run(a: Int) -> Int {\n    let x = a\n    return x + y\n}\n"
        let escaped = try analyze(swift, renamed(swift, "x", to: "`y`"), .swift)
        XCTAssertEqual(renames(in: escaped), [:], "the new name is the property's")
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: escaped))
    }

    /// Repeated runs in one process share a hash seed, so the result is also compared with a fixed expectation,
    /// which each test process, with its own seed, must meet.
    func testRenamesAreDeterministic() throws {
        let old = """
        def summarize(rows, threshold):
            result = []
            total = 0
            for row in rows:
                total += row.score
                result.append(row.name)
            return result, total
        """
        let new = renamed(renamed(old, "result", to: "names"), "total", to: "score_sum")
        let first = try analyze(old, new, .python)
        for _ in 0 ..< 3 {
            XCTAssertEqual(try analyze(old, new, .python), first)
        }
        XCTAssertEqual(renames(in: first), ["result": "names", "total": "score_sum"])
        let nodes = first.nodes.filter { $0.state != .retained }.map { node in
            "\(node.state) \(node.noise.map { "\($0)" } ?? "-") \((node.new ?? node.old)?.label ?? "")"
        }
        let edges = try XCTUnwrap(first.dataFlow).edges.map { edge in
            "\(edge.state) \(edge.old?.symbol ?? "-") \(edge.new?.symbol ?? "-")"
        }
        XCTAssertEqual(nodes.sorted(), [
            "modified rewrite names = []",
            "modified rewrite names.append(row.name)",
            "modified rewrite return names, score_sum",
            "modified rewrite score_sum += row.score",
            "modified rewrite score_sum = 0"
        ])
        XCTAssertEqual(edges.sorted(), [
            "retained result names",
            "retained result names",
            "retained row row",
            "retained row row",
            "retained rows rows",
            "retained total score_sum",
            "retained total score_sum",
            "retained total score_sum"
        ])
    }

    // MARK: Support

    /// `text` with every whole-word `name` replaced by `replacement`.
    private func renamed(_ text: String, _ name: String, to replacement: String) -> String {
        var result = ""
        var word = ""
        func flush() {
            result += word == name ? replacement : word
            word = ""
        }
        for character in text {
            if character.isLetter || character.isNumber || character == "_" {
                word.append(character)
            } else {
                flush()
                result.append(character)
            }
        }
        flush()
        return result
    }

    private func analyze(_ old: String, _ new: String, _ language: RewriteSample) throws -> FunctionFlowDelta {
        let report = try FlowDeltaAnalyzer().analyze(language.comparison(old: old, new: new))
        XCTAssertEqual(report.functionDeltas.count, 1, "\(language)")
        return try XCTUnwrap(report.functionDeltas.first)
    }

    private func renames(in function: FunctionFlowDelta) -> [String: String] {
        FlowRewriteClassifier(
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph,
            oldDataGraph: function.dataFlow?.oldGraph,
            newDataGraph: function.dataFlow?.newGraph,
            noise: FlowNoiseClassifier(entityChange: function.entityChange)
        ).renames.newNames
    }
}
