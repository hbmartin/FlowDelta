import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Near misses of the rewrite rules that change behavior. None of them may be `.rewrite` noise, because noise also
/// silences the causality a real change would carry.
final class RewriteSoundnessTests: XCTestCase {
    // MARK: Inlined and extracted locals

    /// Inlining a local that is written, mutated or passed `inout` moves the write onto the value it copied.
    func testALocalThatIsWrittenOrMutatedIsNotInlined() throws {
        try assertNoRewrite([
            RewritePair(
                .swift,
                "func run() -> Int {\n    var t = self.items\n    t.append(1)\n    return 0\n}\n",
                "func run() -> Int {\n    self.items.append(1)\n    return 0\n}\n",
                "a mutating call on a copy"
            ),
            RewritePair(
                .swift,
                "func run() -> Int {\n    var t = self.n\n    t += 1\n    return 0\n}\n",
                "func run() -> Int {\n    self.n += 1\n    return 0\n}\n",
                "a compound assignment to a copy"
            ),
            RewritePair(
                .go,
                "package run\n\nfunc run(s *S) int {\n\tt := s.pt\n\tt.X = 1\n\treturn 0\n}\n",
                "package run\n\nfunc run(s *S) int {\n\ts.pt.X = 1\n\treturn 0\n}\n",
                "a store into a copied struct"
            ),
            RewritePair(
                .go,
                "package run\n\nfunc run(s *S) int {\n\tt := s.pt\n\tt.Move()\n\treturn 0\n}\n",
                "package run\n\nfunc run(s *S) int {\n\ts.pt.Move()\n\treturn 0\n}\n",
                "a method call that may take the copy's address"
            ),
            RewritePair(
                .go,
                "package run\n\nfunc run(s *S) int {\n\tt := s.pt\n\tuse(&t)\n\treturn 0\n}\n",
                "package run\n\nfunc run(s *S) int {\n\tuse(&s.pt)\n\treturn 0\n}\n",
                "the copy's address"
            ),
            RewritePair(
                .go,
                "package run\n\nfunc run(s *S) int {\n\tt := s.n\n\tt++\n\treturn 0\n}\n",
                "package run\n\nfunc run(s *S) int {\n\ts.n++\n\treturn 0\n}\n",
                "an increment of the copy"
            ),
            RewritePair(
                .python,
                "def run(self):\n    t = self.n\n    t += 1\n    return 0\n",
                "def run(self):\n    self.n += 1\n    return 0\n",
                "an augmented assignment to the copy"
            ),
            RewritePair(
                .javascript,
                "function run() {\n  let t = this.n;\n  t++;\n  return 0;\n}\n",
                "function run() {\n  this.n++;\n  return 0;\n}\n",
                "an update of the copy"
            ),
            RewritePair(
                .javascript,
                "function run() {\n  let t = this.n;\n  [t] = [1];\n  return 0;\n}\n",
                "function run() {\n  [this.n] = [1];\n  return 0;\n}\n",
                "a destructuring assignment to the copy"
            ),
            RewritePair(
                .python,
                "def run(self):\n    t = self.n\n    del t\n    return 0\n",
                "def run(self):\n    del self.n\n    return 0\n",
                "a deletion of the copy"
            )
        ])
        try assertRewrite(RewritePair(
            .python,
            "def run(self):\n    t = self.items\n    t.append(1)\n    return 0\n",
            "def run(self):\n    self.items.append(1)\n    return 0\n",
            "a Python local holds a reference"
        ))
        try assertRewrite(RewritePair(
            .javascript,
            "function run(o) {\n  const t = o;\n  t.n = 1;\n  return 0;\n}\n",
            "function run(o) {\n  o.n = 1;\n  return 0;\n}\n",
            "a script local holds a reference"
        ))
    }

    /// `h(e)` calls `h` with no `this`, but `this.onClick(e)` binds `this`.
    func testAMethodReadIntoALocalIsNotInlinedIntoACall() throws {
        let inline = RewritePair(
            .javascript,
            "function run(e) {\n  const h = this.onClick;\n  h(e);\n  return 0;\n}\n",
            "function run(e) {\n  this.onClick(e);\n  return 0;\n}\n",
            "a call"
        )
        let tagged = RewritePair(
            .typescript,
            "function run(): number {\n  const h = this.tag;\n  h`x`;\n  return 0;\n}\n",
            "function run(): number {\n  this.tag`x`;\n  return 0;\n}\n",
            "a tagged template"
        )
        // Even a plain function stays: a callee could be `eval`, which runs directly only under its own name.
        let plain = RewritePair(
            .javascript,
            "function run(e) {\n  const h = onClick;\n  h(e);\n  return 0;\n}\n",
            "function run(e) {\n  onClick(e);\n  return 0;\n}\n",
            "any callee"
        )
        try assertNoRewrite([inline, tagged, inline.reversed(), tagged.reversed(), plain])
    }

    /// The value's names must mean the same at the use: `t = x` cannot move under a new binding of `x`.
    func testAValueIsNotInlinedWhereItsNamesAreRebound() throws {
        try assertNoRewrite([
            RewritePair(
                .go,
                "package run\n\nfunc run(x, y int) int {\n\tt := x\n\tif x := y; t > 0 {\n\t\treturn x\n\t}\n"
                    + "\treturn 0\n}\n",
                "package run\n\nfunc run(x, y int) int {\n\tif x := y; x > 0 {\n\t\treturn x\n\t}\n\treturn 0\n}\n",
                "an if initializer rebinds x"
            ),
            RewritePair(
                .swift,
                "func run(x: Int, opt: Int?) -> Int {\n    let t = x\n    if let x = opt, t > 0 {\n        return x\n"
                    + "    }\n    return 0\n}\n",
                "func run(x: Int, opt: Int?) -> Int {\n    if let x = opt, x > 0 {\n        return x\n    }\n"
                    + "    return 0\n}\n",
                "an optional binding rebinds x"
            )
        ])
    }

    /// Python evaluates an assignment's right side before its target's subscript.
    func testAPythonAssignmentTargetRunsAfterItsValue() throws {
        try assertNoRewrite([RewritePair(
            .python,
            "def run(a, obj):\n    t = obj.k\n    a[t] = bump(obj)\n    return 0\n",
            "def run(a, obj):\n    a[obj.k] = bump(obj)\n    return 0\n",
            "bump runs before the subscript"
        )])
        try assertRewrite(RewritePair(
            .javascript,
            "function run(a, o, k) {\n  const t = k;\n  a[t] = bump(o);\n  return 0;\n}\n",
            "function run(a, o, k) {\n  a[k] = bump(o);\n  return 0;\n}\n",
            "JavaScript evaluates the target first"
        ))
    }

    /// A value moved where it runs only sometimes, or not at all, is not the same.
    func testAValueIsNotInlinedWhereItMayNotRun() throws {
        let swift = RewriteSample.swift
        func inline(_ use: String, _ inlined: String, _ reason: String) -> RewritePair {
            RewritePair(swift, swift.body("let t = a * b\n    \(use)"), swift.body(inlined), reason)
        }
        try assertNoRewrite([
            inline("return c ?? t", "return c ?? a * b", "the right of ??"),
            inline(
                "if ok, t > 0 {\n        return 1\n    }\n    return 0",
                "if ok, a * b > 0 {\n        return 1\n    }\n    return 0",
                "a later condition"
            ),
            inline("o?.g(t)\n    return 0", "o?.g(a * b)\n    return 0", "an optional chain"),
            inline("assert(t > 0)\n    return 0", "assert(a * b > 0)\n    return 0", "an autoclosure"),
            inline("precondition(t > 0)\n    return 0", "precondition(a * b > 0)\n    return 0", "an autoclosure"),
            inline("Swift.assert(t > 0)\n    return 0", "Swift.assert(a * b > 0)\n    return 0", "a qualified assert"),
            inline(
                "Swift.precondition(t > 0)\n    return 0",
                "Swift.precondition(a * b > 0)\n    return 0",
                "a qualified precondition"
            )
        ])
        let getter = """
        struct Box { var value: Int { print("read"); return 1 } }
        func run(_ box: Box) {
            BODY
        }
        """
        try assertNoRewrite(["`Swift`.`assert`", "Swift /* module */ .assert", "(Swift.assert)"].map { callee in
            RewritePair(
                .swift,
                getter.replacingOccurrences(of: "BODY", with: "let t = box.value; \(callee)(t > 0)"),
                getter.replacingOccurrences(of: "BODY", with: "\(callee)(box.value > 0)"),
                "\(callee) skips a getter in optimized builds"
            )
        })
        let script = RewriteSample.javascript
        try assertNoRewrite([RewritePair(
            script,
            script.body("const t = a * b;\n  o?.g(t);\n  return 0;"),
            script.body("o?.g(a * b);\n  return 0;"),
            "an optional chain"
        )])
    }

    /// A Go map literal's bare key reads a variable, and the syntax cannot tell a map from a struct, whose bare key
    /// names a field. A key counts as a use, and nothing is substituted into one.
    func testAGoCompositeLiteralKeyCountsAsAUse() throws {
        func run(_ body: String) -> String {
            "package run\n\nfunc run(x int) map[int]int {\n\t\(body)\n}\n"
        }
        try assertNoRewrite([
            RewritePair(.go, run("t := x\n\treturn map[int]int{t: t}"), run("return map[int]int{t: x}"), "a key read"),
            RewritePair(.go, run("t := x\n\treturn map[int]int{t: 1}"), run("return map[int]int{x: 1}"), "a map key"),
            RewritePair(.go, run("t := x\n\treturn S{t: 1}"), run("return S{x: 1}"), "a struct field")
        ])
        try assertRewrite(RewritePair(
            .go,
            run("t := x\n\treturn map[int]int{1: t}"),
            run("return map[int]int{1: x}"),
            "a value"
        ))
    }

    /// `typeof missing` is `"undefined"`, but reading `missing` into a local first throws a ReferenceError.
    func testAValueThatReadsANameIsNotMovedIntoTypeof() throws {
        let script = RewriteSample.javascript
        let moved = RewritePair(
            script,
            script.body("const t = missing;\n  return typeof t;"),
            script.body("return typeof missing;"),
            "typeof"
        )
        try assertNoRewrite([moved, moved.reversed()])
        let parenthesized = RewritePair(
            script,
            script.body("const t = missing;\n  return typeof (t);"),
            script.body("return typeof (missing);"),
            "a parenthesized bare name"
        )
        try assertNoRewrite([parenthesized, parenthesized.reversed()])
        try assertRewrite(RewritePair(
            script,
            script.body("const t = \"s\";\n  return typeof t;"),
            script.body("return typeof \"s\";"),
            "a literal reads no name"
        ))
        try assertRewrite(RewritePair(
            script,
            script.body("const t = a;\n  return typeof (t === 1);"),
            script.body("return typeof (a === 1);"),
            "a name inside a comparison still resolves normally"
        ))
    }

    /// A computed key, `[k]`, converts `k` with its `toString` before the values after it run.
    func testAComputedPropertyKeyActsBeforeTheValuesAfterIt() throws {
        let script = RewriteSample.javascript
        try assertNoRewrite([RewritePair(
            script,
            script.body("const t = a;\n  return { [c]: 1, v: t };"),
            script.body("return { [c]: 1, v: a };"),
            "a computed key"
        )])
        let computed = RewritePair(
            .javascript,
            "function run(c) { const t = {[c]: 1}; return [n, t]; }",
            "function run(c) { return [n, {[c]: 1}]; }",
            "computed key conversion can change n before the read"
        )
        try assertNoRewrite([computed, computed.reversed()])
        try assertRewrite(RewritePair(
            script,
            script.body("const t = a;\n  return { k: 1, v: t };"),
            script.body("return { k: 1, v: a };"),
            "a plain key"
        ))
    }

    /// Without data flow, or for a Python `global`, the one use cannot be confirmed.
    /// A Rust local's value runs once, where the `let` stands; a branch, an arm or a loop body may run it any number
    /// of times, a borrow takes the local's own address, and `let mut` declares the local to be changed.
    func testARustValueIsNotInlinedWhereItMayNotRunOrIsBorrowed() throws {
        let rust = RewriteSample.rust
        func inline(_ use: String, _ inlined: String, _ reason: String) -> RewritePair {
            RewritePair(rust, rust.body("let t = a * b;\n    \(use)"), rust.body(inlined), reason)
        }
        try assertNoRewrite([
            inline(
                "let y = if price > 0.0 { t } else { 0.0 };\n    y",
                "let y = if price > 0.0 { a * b } else { 0.0 };\n    y",
                "an if branch"
            ),
            inline(
                "let y = match rate { r if r > 0.0 => t, _ => 0.0 };\n    y",
                "let y = match rate { r if r > 0.0 => a * b, _ => 0.0 };\n    y",
                "a match arm"
            ),
            inline("let y = loop { break t; };\n    y", "let y = loop { break a * b; };\n    y", "a loop body"),
            inline("keep(&t)", "keep(&(a * b))", "a borrow"),
            RewritePair(rust, rust.body("let mut t = a * b;\n    t + price"), rust.body("a * b + price"), "a mut local")
        ])
    }

    func testALocalWhoseUsesAreUnknownIsNotInlined() throws {
        try assertNoRewrite([RewritePair(
            .python,
            "def run(a, b):\n    global t\n    t = a * b\n    return t + 1\n",
            "def run(a, b):\n    global t\n    return a * b + 1\n",
            "the global keeps its value"
        )])
        let go = RewriteSample.go
        let function = try analyze(RewritePair(
            go,
            go.body("d := price * rate\n\treturn price - d"),
            go.body("return price - price*rate"),
            "an inline"
        ))
        XCTAssertTrue(function.nodes.contains { $0.noise == .rewrite }, "the control: with data flow it is one")
        let rebuilt = MatchedFlowDeltaBuilder().build(
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: function.oldGraph,
            newGraph: function.newGraph
        )
        XCTAssertFalse(rebuilt.nodes.contains { $0.noise == .rewrite }, "no data flow, no inline")
    }

    // MARK: Compound assignment and comparison

    /// Swift and Go may read the target after an impure value runs, and the value may change the target.
    func testACompoundAssignmentOfAnImpureValueIsNotARewrite() throws {
        // tree-sitter-swift reads `x + f()` as `(x + f)()`, so the Swift call is in parentheses.
        for (language, expanded) in [(RewriteSample.swift, "x = x + (f())"), (.go, "x = x + f()")] {
            try assertNoRewrite([RewritePair(
                language,
                language.function(expanded),
                language.function("x += f()"),
                "\(language)"
            )])
        }
        let script = RewriteSample.javascript
        try assertRewrite(RewritePair(
            script,
            script.function("x = x + f()"),
            script.function("x += f()"),
            "JavaScript reads x first either way"
        ))
    }

    /// Python asks the left operand first: `a < b` calls `a.__lt__`, but `b > a` calls `b.__gt__`.
    func testAPythonComparisonIsNotCommuted() throws {
        let python = RewriteSample.python
        try assertNoRewrite([
            RewritePair(python, python.condition("a < b"), python.condition("b > a"), "Python"),
            RewritePair(python, python.condition("None < None"), python.condition("None > None"), "the error names <"),
            RewritePair(python, python.condition("1j < 2J"), python.condition("2J > 1j"), "complex ordering throws")
        ])
        try assertRewrite(RewritePair(
            python,
            python.condition("1j == 2J"),
            python.condition("2J == 1j"),
            "complex equality"
        ))
    }

    // MARK: Support

    private func assertNoRewrite(_ pairs: [RewritePair], file: StaticString = #filePath, line: UInt = #line) throws {
        for pair in pairs {
            let function = try analyze(pair)
            let rewrites = function.nodes.filter { $0.noise == .rewrite }.compactMap { ($0.new ?? $0.old)?.label }
            XCTAssertEqual(rewrites, [], "\(pair.language): \(pair.reason)", file: file, line: line)
            XCTAssertNotEqual(
                FlowNoiseFilter.noiseLevel(of: function),
                .rewrite,
                "\(pair.language): \(pair.reason)",
                file: file,
                line: line
            )
        }
    }

    private func assertRewrite(_ pair: RewritePair, file: StaticString = #filePath, line: UInt = #line) throws {
        let function = try analyze(pair)
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .rewrite, pair.reason, file: file, line: line)
    }

    private func analyze(_ pair: RewritePair) throws -> FunctionFlowDelta {
        let report = try FlowDeltaAnalyzer().analyze(pair.language.comparison(old: pair.old, new: pair.new))
        XCTAssertEqual(report.functionDeltas.count, 1, "\(pair.language): \(pair.reason)")
        return try XCTUnwrap(report.functionDeltas.first)
    }
}

/// An old and a new function in one sample language, and why they are or are not a rewrite.
struct RewritePair {
    let language: RewriteSample
    let old: String
    let new: String
    let reason: String

    init(_ language: RewriteSample, _ old: String, _ new: String, _ reason: String) {
        self.language = language
        self.old = old
        self.new = new
        self.reason = reason
    }

    func reversed() -> RewritePair {
        RewritePair(language, new, old, "\(reason), extracted")
    }
}
