@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Rewrites that keep behavior are `.rewrite` noise; near misses that change behavior stay real changes.
final class RewriteClassifierTests: XCTestCase {
    // MARK: Compound assignment

    func testCompoundAssignmentIsAnExpansionInEveryLanguageWithTheOperator() throws {
        for op in ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"] {
            for language in [RewriteSample.swift, .javascript, .typescript, .go] {
                let expanded = language.function("x = x \(op) b")
                let compound = language.function("x \(op)= b")
                XCTAssertEqual(try noise(expanded, compound, language), .rewrite, "\(language) \(op)= forward")
                XCTAssertEqual(try noise(compound, expanded, language), .rewrite, "\(language) \(op)= backward")
            }
        }
    }

    /// tree-sitter-swift reads `x &= b` as a custom infix operator, so the pairing leaves the statement removed
    /// and its replacement added; the pair is still one rewrite.
    func testAReplacedStatementInAnEquivalentFormIsARewrite() throws {
        let swift = RewriteSample.swift
        let function = try analyze(swift.function("x = x & b"), swift.function("x &= b"), swift)
        XCTAssertEqual(
            changes(in: function).filter { !$0.hasPrefix("affected") },
            ["added rewrite x &= b", "removed rewrite x = x & b"]
        )
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite)
        let changed = try analyze(swift.function("x = x & b"), swift.function("x |= b"), swift)
        XCTAssertFalse(changed.nodes.contains { $0.noise == .rewrite }, "a different operator")
        let moved = try analyze(
            swift.body("var x = a\n    x = x & b\n    log(x)\n    return x"),
            swift.body("var x = a\n    log(x)\n    x &= b\n    return x"),
            swift
        )
        XCTAssertFalse(moved.nodes.contains { $0.noise == .rewrite }, "a replacement elsewhere")
    }

    /// A replaced statement that ends a loop body moves the back edge from the old statement to the new one, and
    /// one that starts a `repeat` body moves the back edge into it; an equivalent statement leaves the loop as it was.
    func testAReplacedStatementInALoopBodyDoesNotChangeTheLoop() throws {
        let swift = RewriteSample.swift
        let loops = [
            ("for item in items {\n        ", "\n    }"),
            ("repeat {\n        ", "\n    } while x > c"),
            ("while x > c {\n        ", "\n    }")
        ]
        for (header, footer) in loops {
            let function = try analyze(
                swift.body("var x = a\n    \(header)x = x & b\(footer)\n    return x"),
                swift.body("var x = a\n    \(header)x &= b\(footer)\n    return x"),
                swift
            )
            XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite, header)
            XCTAssertEqual(function.classifications, [], header)
            // The added and removed statements stand for each other, so neither is a change of its own.
            let lookup = DeltaNodeLookup(function.nodes)
            let added = try XCTUnwrap(function.nodes.first { $0.state == .added }?.new)
            let removed = try XCTUnwrap(function.nodes.first { $0.state == .removed }?.old)
            XCTAssertTrue(lookup.isUnchanged(new: added.id), header)
            XCTAssertTrue(lookup.isUnchanged(old: removed.id), header)
        }
    }

    func testCompoundAssignmentKeepsItsValueAndChecksMemberTargets() throws {
        let swift = RewriteSample.swift
        XCTAssertEqual(try noise(swift.function("x = x - (a + b)"), swift.function("x -= a + b"), swift), .rewrite)
        XCTAssertEqual(try noise(swift.function("x = x * (b)"), swift.function("x *= b"), swift), .rewrite)
        let script = RewriteSample.javascript
        XCTAssertNil(
            try noise(script.function("this.count = this.count + 1"), script.function("this.count += 1"), script)
        )
        XCTAssertNil(
            try noise(script.function("o.p.q = o.p.q << 2"), script.function("o.p.q <<= 2"), script)
        )
        let go = RewriteSample.go
        XCTAssertEqual(try noise(go.function("s.n = s.n + b"), go.function("s.n += b"), go), .rewrite)
    }

    func testCompoundAssignmentNearMissesStayRealChanges() throws {
        let swift = RewriteSample.swift
        let script = RewriteSample.javascript
        let cases: [(RewriteSample, String, String, String)] = [
            (script, "a[f()] = a[f()] + 1", "a[f()] += 1", "f() would run twice"),
            (script, "a[i] = a[i] + 1", "a[i] += 1", "subscripts are not plain targets"),
            (swift, "x = b - x", "x -= b", "operand order is kept"),
            (swift, "x = b + x", "x += b", "+ joins strings, so its order is kept too"),
            (swift, "x = x - a + b", "x -= a + b", "x -= a + b is x = x - (a + b)"),
            (swift, "x = y + 1", "x += 1", "a different variable"),
            (swift, "x = x + 1", "x -= 1", "a different operator"),
            (script, "x = x && b", "x &&= b", "logical assignment short-circuits"),
            (script, "x = x + f()", "x += g()", "a different value"),
            (RewriteSample.python, "x = x + b", "x += b", "Python's += mutates lists in place"),
            (RewriteSample.rust, "x = x + b", "x += b", "Rust's += calls AddAssign, which a type implements apart"),
            (RewriteSample.rust, "s.n = s.n + b", "s.n += b", "so does a field's")
        ]
        for (language, old, new, reason) in cases {
            XCTAssertNil(try noise(language.function(old), language.function(new), language), reason)
        }
    }

    // MARK: Commuted comparison

    func testCommutedComparisonsAreRewrites() throws {
        let pairs = [
            ("a < b", "b > a"),
            ("a <= b", "b >= a"),
            ("a > b", "b < a"),
            ("a == b", "b == a"),
            ("a != b", "b != a")
        ]
        // Python and scripts compare identifiers only where it cannot call user code; see below and
        // `RewriteSoundnessTests.testAPythonComparisonIsNotCommuted`.
        for language in [RewriteSample.swift, .go, .rust] {
            for (old, new) in pairs {
                XCTAssertEqual(
                    try noise(language.condition(old), language.condition(new), language),
                    .rewrite,
                    "\(language): \(old) → \(new)"
                )
            }
        }
        for language in [RewriteSample.swift, .go] {
            XCTAssertEqual(
                try noise(language.condition("a.count >= limit"), language.condition("limit <= a.count"), language),
                .rewrite
            )
        }
        for language in [RewriteSample.typescript, .javascript, .python] {
            for (old, new) in pairs + [("a.count >= limit", "limit <= a.count")] {
                XCTAssertNil(try noise(language.condition(old), language.condition(new), language))
            }
            XCTAssertEqual(try noise(language.condition("1 < 2"), language.condition("2 > 1"), language), .rewrite)
        }
        let script = RewriteSample.typescript
        XCTAssertEqual(try noise(script.condition("a === b"), script.condition("b === a"), script), .rewrite)
        XCTAssertEqual(try noise(script.condition("a !== b"), script.condition("b !== a"), script), .rewrite)
        XCTAssertEqual(
            try noise(script.condition("ok && 1 < 2"), script.condition("ok && 2 > 1"), script),
            .rewrite,
            "a commuted comparison inside a larger condition"
        )
    }

    func testRustRequiresPrimitiveEvidenceForFieldComparisons() throws {
        let source = """
        #[derive(PartialEq, PartialOrd)]
        struct Measure(u32);
        struct Record { count: Measure }
        fn run(a: Record, limit: Measure) -> bool { a.count >= limit }
        """
        let commuted = source.replacingOccurrences(of: "a.count >= limit", with: "limit <= a.count")
        XCTAssertNil(try noise(source, commuted, .rust))
    }

    func testRustCommutesPrimitiveLiteralComparisons() throws {
        let pairs = [
            ("false == true", "true == false"),
            ("'a' < 'b'", "'b' > 'a'"),
            ("1u8 < 2u8", "2u8 > 1u8"),
            ("1.0f64 < 2.0f64", "2.0f64 > 1.0f64")
        ]
        for (old, new) in pairs {
            XCTAssertEqual(
                try noise(RewriteSample.rust.condition(old), RewriteSample.rust.condition(new), .rust),
                .rewrite,
                old
            )
        }
    }

    func testCommutedComparisonsWithEffectsOrWrongOperatorsStayRealChanges() throws {
        let script = RewriteSample.typescript
        let cases = [
            ("f() < b", "b > f()", "a call"),
            ("a[i] < b", "b > a[i]", "a subscript"),
            ("i++ < b", "b > i++", "an increment"),
            ("a < b", "b < a", "not mirrored"),
            ("a < b", "a > b", "a different comparison"),
            ("a - b < c", "c > b - a", "a different operand")
        ]
        for (old, new, reason) in cases {
            XCTAssertNil(try noise(script.condition(old), script.condition(new), script), reason)
        }
        let swift = RewriteSample.swift
        XCTAssertNil(try noise(swift.condition("try f() < b"), swift.condition("b > (try f())"), swift))
    }

    // MARK: Inlined and extracted locals

    func testInliningAPureSingleUseLocalIsARewrite() throws {
        let go = RewriteSample.go
        let inlined = try analyze(
            go.body("d := price * rate\n\treturn price - d"), go.body("return price - price*rate"), go
        )
        XCTAssertEqual(
            changes(in: inlined),
            ["modified rewrite return price - price*rate", "removed rewrite d := price * rate"]
        )
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: inlined), .rewrite)

        let script = RewriteSample.typescript
        let extracted = try analyze(
            script.body("return a * c * (1 + r);"), script.body("const t = a * c;\n  return t * (1 + r);"), script
        )
        XCTAssertEqual(
            changes(in: extracted),
            ["added rewrite const t = a * c;", "modified rewrite return t * (1 + r);"]
        )
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: extracted), .rewrite)

        let swift = RewriteSample.swift
        let parenthesized = try analyze(
            swift.body("let t = a + b\n    return t * c"), swift.body("return (a + b) * c"), swift
        )
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: parenthesized), .rewrite)
        let python = RewriteSample.python
        let call = try analyze(python.body("t = a * b\n    return f(t)"), python.body("return f(a * b)"), python)
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: call), .rewrite, "the call runs after its argument")
    }

    func testScriptInliningKeepsReceiverAndConditionalArgumentsBehavioral() throws {
        for language in [RewriteSample.javascript, .typescript] {
            let cases = [
                ("const t = obj.method;\n  return t();", "return obj.method();"),
                ("const t = eval;\n  return t(code);", "return eval(code);"),
                ("const t = x + 1;\n  return target?.(t);", "return target?.(x + 1);"),
                ("const t = x + 1;\n  return target?.method(t);", "return target?.method(x + 1);"),
                ("const t = x + 1;\n  return target?.[t];", "return target?.[x + 1];")
            ]
            for (old, new) in cases {
                XCTAssertNil(try noise(language.body(old), language.body(new), language))
                XCTAssertNil(try noise(language.body(new), language.body(old), language))
            }
        }
    }

    func testParallelDataEdgesFollowRenamedSymbols() throws {
        let script = RewriteSample.javascript
        let function = try analyze(
            script.body("let left = a, right = b;\n  return left - right;"),
            script.body("let z = a, q = b;\n  return z - q;"),
            script
        )
        let edges = try XCTUnwrap(function.dataFlow).edges.filter { ["left", "right"].contains($0.old?.symbol ?? "") }
        XCTAssertEqual(edges.count, 2)
        XCTAssertEqual(Set(edges.map(\.state)), [.retained])
        XCTAssertEqual(
            Set(edges.map { "\($0.old?.symbol ?? "") → \($0.new?.symbol ?? "")" }),
            ["left → z", "right → q"]
        )
    }

    func testMovingALocalThatChangesWhenItsValueRunsIsARealChange() throws {
        let swift = RewriteSample.swift
        let cases = [
            ("let t = a + b\n    return t * c", "return a + b * c", "precedence changes without parentheses"),
            ("let t = a * b\n    log()\n    return t + c", "log()\n    return a * b + c", "not adjacent"),
            ("let t = a * b\n    return t + t", "return a * b + a * b", "two uses"),
            ("let t = f()\n    return t + 1", "return f() + 1", "an impure value"),
            ("let t = a * b\n    return g() + t", "return g() + a * b", "an effect runs first"),
            ("let t = a * b\n    return items.map { $0 + t }", "return items.map { $0 + a * b }", "a closure"),
            ("let t = a * b\n    return ok && t > 0", "return ok && a * b > 0", "short-circuited"),
            ("let t = a * b\n    return ok ? t : 0", "return ok ? a * b : 0", "a conditional branch"),
            ("let t: Double = a * b\n    return t + c", "return a * b + c", "a type annotation")
        ]
        for (old, new, reason) in cases {
            let function = try analyze(swift.body(old), swift.body(new), swift)
            XCTAssertNil(FlowNoiseFilter.noiseLevel(of: function), reason)
            XCTAssertFalse(function.nodes.contains { $0.noise == .rewrite }, reason)
        }
        let go = RewriteSample.go
        let unordered = try analyze(go.body("d := a * b\n\treturn d + g()"), go.body("return a*b + g()"), go)
        XCTAssertNil(FlowNoiseFilter.noiseLevel(of: unordered), "Go leaves operand order open")
    }

    /// A Swift `do` begins at a structural `do-entry` node; the first statement after it still rewrites.
    func testRewritesRightAfterASwiftDoEntry() throws {
        let swift = RewriteSample.swift
        let inlined = try analyze(
            swift
                .body("do {\n        let t = a * b\n        sink(t)\n        try work()\n    } catch {}\n    return 0"),
            swift.body("do {\n        sink(a * b)\n        try work()\n    } catch {}\n    return 0"),
            swift
        )
        XCTAssertEqual(
            changes(in: inlined).filter { !$0.hasPrefix("affected") },
            ["modified rewrite sink(a * b)", "removed rewrite let t = a * b"]
        )
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: inlined), .rewrite)
        let compound = try analyze(
            swift.body("var x = a\n    do {\n        x = x + b\n        try work()\n    } catch {}\n    return x"),
            swift.body("var x = a\n    do {\n        x += b\n        try work()\n    } catch {}\n    return x"),
            swift
        )
        XCTAssertEqual(changes(in: compound), ["modified rewrite x += b"])
    }

    func testRewritesDoNotTriggerDataCausality() throws {
        let swift = RewriteSample.swift
        let function = try analyze(
            swift.body("var x = a\n    x = x + b\n    return x"),
            swift.body("var x = a\n    x += b\n    return x"),
            swift
        )
        XCTAssertEqual(changes(in: function), ["modified rewrite x += b"])
        XCTAssertFalse(function.nodes.contains { $0.state == .affected })
    }

    func testRewriteNarrationAndConcern() throws {
        let swift = RewriteSample.swift
        let report = try analyzeReport(swift.function("x = x + b"), swift.function("x += b"), swift)
        XCTAssertEqual(report.concerns?.map(\.kind), [.refactoring])
        let steps = FlowWalkthrough.steps(for: report, policy: .hideCosmetic)
        XCTAssertEqual(steps.map(\.narration), ["Changes `x = x + b` to `x += b` (equivalent rewrite)"])
    }

    // MARK: Noise level

    func testNoiseLevelToleratesEdgesThatRerouteAroundARewrite() {
        let graph = RewriteGraphFixture()
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: graph.inline()), .rewrite)
        XCTAssertNil(
            FlowNoiseFilter.noiseLevel(of: graph.inline(declarationNoise: nil)),
            "the removed declaration is not a rewrite"
        )
        XCTAssertNil(
            FlowNoiseFilter.noiseLevel(of: graph.inline(newEdgeKind: .conditionTrue)),
            "the new edge is not the one it replaces"
        )
        XCTAssertNil(
            FlowNoiseFilter.noiseLevel(of: graph.inline(extraNewEdge: true)),
            "an unrelated new edge"
        )
        XCTAssertNil(
            FlowNoiseFilter.noiseLevel(of: graph.inline(declarationNoise: .formatting)),
            "only a rewrite may add or remove a node"
        )
    }

    // MARK: Support

    private func noise(_ old: String, _ new: String, _ language: RewriteSample) throws -> FlowNoiseLevel? {
        try FlowNoiseFilter.noiseLevel(of: analyze(old, new, language))
    }

    private func analyze(_ old: String, _ new: String, _ language: RewriteSample) throws -> FunctionFlowDelta {
        let report = try analyzeReport(old, new, language)
        XCTAssertEqual(report.functionDeltas.count, 1, "\(language)")
        return try XCTUnwrap(report.functionDeltas.first)
    }

    private func analyzeReport(_ old: String, _ new: String, _ language: RewriteSample) throws
        -> RevisionFlowDeltaReport
    {
        try FlowDeltaAnalyzer().analyze(language.comparison(old: old, new: new))
    }

    /// The changed nodes as `state noise label`, sorted.
    private func changes(in function: FunctionFlowDelta) -> [String] {
        function.nodes.filter { $0.state != .retained }.map { node in
            let label = (node.state == .removed ? node.old : node.new)?.label ?? ""
            return "\(node.state.rawValue) \(node.noise?.displayName ?? "real") \(label)"
        }.sorted()
    }
}
