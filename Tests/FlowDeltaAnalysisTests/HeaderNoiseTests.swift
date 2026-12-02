@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import XCTest

/// Switch, case and catch nodes compare only their headers: an edit inside a body never changes them, and a
/// formatting or optional-syntax edit inside a header is that noise.
final class HeaderNoiseTests: XCTestCase {
    func testBodyEditsLeaveSwitchCaseAndCatchNodesRetained() throws {
        for sample in HeaderSamples.bodyEdits {
            let function = try onlyFunction(sample)
            let headers = headerNodes(in: function)
            XCTAssertFalse(headers.isEmpty, sample.path)
            for node in headers {
                XCTAssertEqual(node.state, .retained, "\(sample.path): \(label(node))")
                XCTAssertNil(node.noise, "\(sample.path): \(label(node))")
            }
            XCTAssertTrue(
                function.nodes.contains { $0.state == .modified && $0.noise == nil },
                "\(sample.path): the body edits are real changes"
            )
        }
    }

    func testHeaderFormattingIsFormattingNoise() throws {
        for sample in HeaderSamples.headerFormatting {
            let function = try onlyFunction(sample)
            // Causality from a noisy trigger is pruned by the noise filter, not here.
            let changed = function.nodes.filter { $0.state != .retained && $0.state != .affected }
            XCTAssertFalse(changed.isEmpty, sample.path)
            for node in changed {
                XCTAssertEqual(node.state, .modified, "\(sample.path): \(label(node))")
                XCTAssertEqual(node.noise, .formatting, "\(sample.path): \(label(node))")
            }
            XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .formatting, sample.path)
        }
    }

    func testOptionalSyntaxInAHeaderIsOptionalSyntax() throws {
        let function = try onlyFunction(HeaderSample(
            path: "run.py",
            language: .python,
            old: "def run(x):\n    try:\n        work()\n    except (ValueError, KeyError):\n        log(x)\n",
            new: "def run(x):\n    try:\n        work()\n    except (ValueError, KeyError,):\n        log(x)\n"
        ))
        let changed = function.nodes.filter { $0.state != .retained }
        XCTAssertEqual(changed.map { $0.new?.kind }, [.catchBlock])
        XCTAssertEqual(changed.map(\.noise), [.optionalSyntax])
        XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .optionalSyntax)
    }

    /// Parentheses around a switch subject are optional; the decision nodes are classified once paired.
    func testOptionalParenthesesAroundASwitchSubjectAreOptionalSyntax() throws {
        let swift = "func run(x: Int) {\n    switch SUBJECT {\n    case 1:\n        sink(1)\n    default:\n"
            + "        break\n    }\n}\n"
        let go = "package run\n\nfunc run(x int) {\n\tswitch SUBJECT {\n\tcase 1:\n\t\tsink(1)\n\t}\n}\n"
        let samples = [(swift, "run.swift", SourceLanguage.swift), (go, "run.go", .go)].map { text, path, language in
            HeaderSample(
                path: path,
                language: language,
                old: text.replacingOccurrences(of: "SUBJECT", with: "x"),
                new: text.replacingOccurrences(of: "SUBJECT", with: "(x)")
            )
        }
        for sample in samples {
            let built = try BuiltSample(sample)
            let old = try XCTUnwrap(built.old.nodes.first { $0.label == "switch x" }, sample.path)
            let new = try XCTUnwrap(built.new.nodes.first { $0.label == "switch (x)" }, sample.path)
            let result = built.classifier.classify(old: old, new: new)
            XCTAssertEqual(result.state, .modified, sample.path)
            XCTAssertEqual(result.noise, .optionalSyntax, sample.path)
        }
    }

    /// Extra parentheses around a whole header, `switch ((x))` for `switch (x)`, are optional syntax end to end,
    /// as Python's redundant parentheses are: the function is noise and its concern cosmetic.
    func testRedundantParenthesesAroundAHeaderAreOptionalSyntax() throws {
        for sample in HeaderSamples.redundantParentheses {
            let report = try Self.analyze(sample)
            let function = try XCTUnwrap(report.functionDeltas.first, sample.path)
            let changed = function.nodes.filter { $0.state != .retained }
            XCTAssertEqual(changed.map(\.state), [.modified], "\(sample.path): \(sample.new)")
            XCTAssertEqual(changed.map(\.noise), [.optionalSyntax], "\(sample.path): \(sample.new)")
            XCTAssertEqual(FlowNoiseFilter.noiseLevel(of: function), .optionalSyntax, "\(sample.path): \(sample.new)")
            XCTAssertEqual(report.concerns?.map(\.kind), [.cosmetic], "\(sample.path): \(sample.new)")
        }
        let script = HeaderSamples.redundantParentheses[0]
        let changed = try onlyFunction(HeaderSample(
            path: script.path,
            language: script.language,
            old: script.old,
            new: script.old.replacingOccurrences(of: "switch (x)", with: "switch ((x) + 1)")
        ))
        XCTAssertTrue(
            changed.nodes.contains { $0.state == .modified && $0.noise == nil },
            "parentheses around part of a header are not the whole header's"
        )
    }

    /// A graph decoded from a report made before 0.4 lists a case, catch or switch construct as the node's only
    /// syntax. The node still compares only its header.
    func testNodesThatListTheirWholeConstructCompareTheirHeaders() throws {
        let built = try BuiltSample(HeaderSample(
            path: "run.swift",
            language: .swift,
            old: HeaderSamples.swiftSwitchAndCatch(value: "1", sink: "sink(1)", type: "Failure", handler: "log"),
            new: HeaderSamples.swiftSwitchAndCatch(value: "1", sink: "sink(2)", type: "Failure", handler: "report")
        ))
        for kind in ["switch_statement", "switch_entry", "catch_block"] {
            let old = try built.wholeConstructNode(kind: kind, onTarget: false)
            let new = try built.wholeConstructNode(kind: kind, onTarget: true)
            let result = built.classifier.classify(old: old, new: new)
            XCTAssertEqual(result.state, .retained, kind)
            XCTAssertNil(result.noise, kind)
        }
    }

    func testACaseOrCatchHeaderEditIsARealChange() throws {
        let function = try onlyFunction(HeaderSample(
            path: "run.swift",
            language: .swift,
            old: HeaderSamples.swiftSwitchAndCatch(value: "1", sink: "sink(1)", type: "Failure", handler: "log"),
            new: HeaderSamples.swiftSwitchAndCatch(value: "2", sink: "sink(1)", type: "Timeout", handler: "log")
        ))
        let changed = function.nodes.filter { $0.state == .modified }
        XCTAssertEqual(Set(changed.compactMap { $0.new?.kind }), [.switchCase, .catchBlock])
        XCTAssertTrue(changed.allSatisfy { $0.noise == nil })
    }

    /// A deferred copy runs its owner's code, so it compares as its owner: a formatting edit in the `defer` body
    /// is formatting on every copy, and a real edit is real on every copy.
    func testDeferCopiesCompareAsTheirOwner() throws {
        let old = """
        func run(x: Int) -> Int {
            defer { finish(x) }
            if x > 0 {
                return 1
            }
            return 0
        }
        """
        let formatted = try onlyFunction(HeaderSample(
            path: "run.swift",
            language: .swift,
            old: old,
            new: old.replacingOccurrences(of: "finish(x)", with: "finish(x /* last */)")
        ))
        let copies = formatted.nodes.filter { $0.new?.synthesis?.role == FlowNodeSynthesis.deferCopy }
        XCTAssertGreaterThan(copies.count, 1)
        XCTAssertTrue(copies.allSatisfy { $0.state == .modified && $0.noise == .formatting })

        let edited = try onlyFunction(HeaderSample(
            path: "run.swift",
            language: .swift,
            old: old,
            new: old.replacingOccurrences(of: "finish(x)", with: "finish(x + 1)")
        ))
        let editedCopies = edited.nodes.filter { $0.new?.synthesis?.role == FlowNodeSynthesis.deferCopy }
        XCTAssertEqual(editedCopies.count, copies.count)
        XCTAssertTrue(editedCopies.allSatisfy { $0.state == .modified && $0.noise == nil })
    }

    // MARK: Support

    /// A sample's analyzed function with a classifier, to classify nodes the pairing would not pair.
    private struct BuiltSample {
        let change: EntityChange
        let old: ControlFlowGraph
        let new: ControlFlowGraph
        let classifier: FlowNoiseClassifier

        init(_ sample: HeaderSample) throws {
            let function = try XCTUnwrap(HeaderNoiseTests.analyze(sample).functionDeltas.first, sample.path)
            change = function.entityChange
            old = try XCTUnwrap(function.oldGraph)
            new = try XCTUnwrap(function.newGraph)
            classifier = FlowNoiseClassifier(entityChange: change)
        }

        /// A node that lists only the first construct of `kind`, as builders before 0.4 made it.
        func wholeConstructNode(kind: String, onTarget: Bool) throws -> FlowNode {
            let body = try XCTUnwrap(onTarget ? change.new?.body : change.old?.body)
            let construct = try XCTUnwrap(body.firstDescendant(kind: kind), kind)
            let nodeKind: FlowNodeKind = switch kind {
            case "switch_entry": .switchCase
            case "catch_block": .catchBlock
            default: .condition
            }
            return FlowNode(
                id: StableID(rawValue: kind),
                kind: nodeKind,
                label: kind,
                sourceRanges: [construct.range],
                syntaxIDs: [construct.id],
                sourceOrder: 0
            )
        }
    }

    private static func analyze(_ sample: HeaderSample) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: sample.path, revision: base, language: sample.language, text: sample.old),
                new: SourceSnapshot(path: sample.path, revision: target, language: sample.language, text: sample.new)
            )
        ]))
    }

    private func onlyFunction(_ sample: HeaderSample) throws -> FunctionFlowDelta {
        let report = try Self.analyze(sample)
        XCTAssertEqual(report.functionDeltas.count, 1, sample.path)
        return try XCTUnwrap(report.functionDeltas.first, sample.path)
    }

    private func headerNodes(in function: FunctionFlowDelta) -> [FlowNodeDelta] {
        function.nodes.filter { node in
            guard let flow = node.new ?? node.old, !flow.isStructural else { return false }
            switch flow.kind {
            case .switchCase, .catchBlock:
                return true
            case .condition:
                return flow.label.hasPrefix("switch")
            default:
                return false
            }
        }
    }

    private func label(_ node: FlowNodeDelta) -> String {
        "\(node.state.rawValue) \((node.new ?? node.old)?.label ?? "?")"
    }
}

/// A function before and after an edit, in one file.
private struct HeaderSample {
    let path: String
    let language: SourceLanguage
    let old: String
    let new: String
}

/// The multi-language samples, kept apart from the tests so each test stays short.
private enum HeaderSamples {
    /// A Swift switch with one case and a default, and a `do` with one typed catch.
    static func swiftSwitchAndCatch(value: String, sink: String, type: String, handler: String) -> String {
        """
        func run(x: Int) {
            switch x {
            case \(value):
                \(sink)
            default:
                sink(0)
            }
            do {
                try work()
            } catch let error as \(type) {
                \(handler)(error)
            }
        }
        """
    }

    /// A second pair of parentheses around a JavaScript or TypeScript `switch`, `if`, `while` or `do`-`while`
    /// header, and around a Swift and a Go condition.
    static let redundantParentheses: [HeaderSample] = {
        let constructs = [
            ("switch (x) {\n    case 1:\n      sink(1);\n  }", "switch (x)", "switch ((x))"),
            ("if (a) {\n    sink(1);\n  }", "if (a)", "if ((a))"),
            ("while (a) {\n    a = next();\n  }", "while (a)", "while ((a))"),
            ("do {\n    a = next();\n  } while (a);", "while (a)", "while ((a))")
        ]
        var result: [HeaderSample] = []
        for (path, language, signature) in [
            ("run.js", SourceLanguage.javascript, "function run(x, a)"),
            ("run.ts", .typescript, "function run(x: number, a: boolean): number")
        ] {
            for (body, old, new) in constructs {
                let text = "\(signature) {\n  \(body)\n  return x;\n}\n"
                result.append(HeaderSample(
                    path: path,
                    language: language,
                    old: text,
                    new: text.replacingOccurrences(of: old, with: new)
                ))
            }
        }
        let swift = "func run(a: Bool) -> Int {\n    if (a) {\n        sink(1)\n    }\n    return 0\n}\n"
        let go = "package run\n\nfunc run(a bool) int {\n\tif (a) {\n\t\tsink(1)\n\t}\n\treturn 0\n}\n"
        for (path, language, text) in [("run.swift", SourceLanguage.swift, swift), ("run.go", .go, go)] {
            result.append(HeaderSample(
                path: path,
                language: language,
                old: text,
                new: text.replacingOccurrences(of: "if (a)", with: "if ((a))")
            ))
        }
        // A loop header keeps its keyword, so its condition's one optional pair is not the header's first token.
        let loops = [
            ("run.swift", SourceLanguage.swift, "func run(a: Bool) {\n    while a {\n        step()\n    }\n}\n", "a"),
            ("run.py", .python, "def run(a):\n    while a:\n        step()\n", "a"),
            ("run.go", .go, "package run\n\nfunc run(a bool) {\n\tfor a {\n\t\tstep()\n\t}\n}\n", "a")
        ]
        for (path, language, text, condition) in loops {
            let keyword = language == .go ? "for" : "while"
            result.append(HeaderSample(
                path: path,
                language: language,
                old: text,
                new: text.replacingOccurrences(of: "\(keyword) \(condition)", with: "\(keyword) (\(condition))")
            ))
        }
        return result
    }()

    /// Edits inside case and catch bodies, with every header unchanged.
    static let bodyEdits = [
        HeaderSample(
            path: "run.swift",
            language: .swift,
            old: """
            func run(x: Int) -> Int {
                switch x {
                case 1:
                    sink(1)
                default:
                    sink(0)
                }
                do {
                    try work()
                } catch let error as Failure {
                    log(error)
                } catch {
                    log(2)
                }
                return x
            }
            """,
            new: """
            func run(x: Int) -> Int {
                switch x {
                case 1:
                    sink(10)
                default:
                    sink(20)
                }
                do {
                    try work()
                } catch let error as Failure {
                    report(error)
                } catch {
                    log(3)
                }
                return x
            }
            """
        ),
        HeaderSample(
            path: "run.ts",
            language: .typescript,
            old: script(
                signature: "function run(x: number): number",
                first: "sink(1)",
                second: "sink(0)",
                handler: "log"
            ),
            new: script(
                signature: "function run(x: number): number",
                first: "sink(10)",
                second: "sink(20)",
                handler: "report"
            )
        ),
        HeaderSample(
            path: "run.js",
            language: .javascript,
            old: script(signature: "function run(x)", first: "sink(1)", second: "sink(0)", handler: "log"),
            new: script(signature: "function run(x)", first: "sink(10)", second: "sink(20)", handler: "report")
        ),
        HeaderSample(
            path: "run.py",
            language: .python,
            old: """
            def run(x):
                try:
                    work()
                except ValueError as error:
                    log(error)
                except KeyError:
                    log(2)
                return x
            """,
            new: """
            def run(x):
                try:
                    work()
                except ValueError as error:
                    report(error)
                except KeyError:
                    log(3)
                return x
            """
        ),
        HeaderSample(
            path: "run.go",
            language: .go,
            old: """
            package run

            func run(x int) int {
            \tswitch y := x * 2; y {
            \tcase 1:
            \t\tsink(1)
            \tdefault:
            \t\tsink(0)
            \t}
            \treturn x
            }
            """,
            new: """
            package run

            func run(x int) int {
            \tswitch y := x * 2; y {
            \tcase 1:
            \t\tsink(10)
            \tdefault:
            \t\tsink(20)
            \t}
            \treturn x
            }
            """
        )
    ]

    /// Whitespace and comments inside switch, case and catch headers.
    static let headerFormatting = [
        HeaderSample(
            path: "run.swift",
            language: .swift,
            old: """
            func run(x: Int) {
                switch x {
                case 1, 2:
                    sink(1)
                default:
                    sink(0)
                }
                do {
                    try work()
                } catch let error as Failure {
                    log(error)
                }
            }
            """,
            new: """
            func run(x: Int) {
                switch   x {
                case 1,  /* small */ 2:
                    sink(1)
                default:
                    sink(0)
                }
                do {
                    try work()
                } catch  let error  as Failure {
                    log(error)
                }
            }
            """
        ),
        HeaderSample(
            path: "run.ts",
            language: .typescript,
            old: """
            function run(x: number) {
              switch (x) {
                case 1:
                  sink(1);
              }
              try {
                work();
              } catch (error) {
                log(error);
              }
            }
            """,
            new: """
            function run(x: number) {
              switch ( x /* subject */ ) {
                case  1 /* one */ :
                  sink(1);
              }
              try {
                work();
              } catch ( error /* any */ ) {
                log(error);
              }
            }
            """
        ),
        HeaderSample(
            path: "run.py",
            language: .python,
            old: """
            def run(x):
                try:
                    work()
                except (ValueError, KeyError) as error:
                    log(error)
            """,
            new: """
            def run(x):
                try:
                    work()
                except (ValueError,  # bad input
                        KeyError) as error:
                    log(error)
            """
        ),
        HeaderSample(
            path: "run.go",
            language: .go,
            old: "package run\n\nfunc run(x int) {\n\tswitch x {\n\tcase 1:\n\t\tsink(1)\n\t}\n}\n",
            new: "package run\n\nfunc run(x int) {\n\tswitch  x /* subject */ {\n\tcase  1 /* one */ :\n"
                + "\t\tsink(1)\n\t}\n}\n"
        )
    ]

    /// A script function with a two-case switch and a try with one catch.
    private static func script(signature: String, first: String, second: String, handler: String) -> String {
        """
        \(signature) {
          switch (x) {
            case 1:
              \(first);
              break;
            default:
              \(second);
          }
          try {
            work();
          } catch (error) {
            \(handler)(error);
          }
          return x;
        }
        """
    }
}
