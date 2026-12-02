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
