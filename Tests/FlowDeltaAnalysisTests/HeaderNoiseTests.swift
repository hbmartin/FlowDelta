@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import XCTest

/// Switch, case and catch nodes compare only their headers: an edit inside a body never changes them, and a
/// formatting or optional-syntax edit inside a header is that noise.
final class HeaderNoiseTests: XCTestCase {
    private struct Sample {
        let path: String
        let language: SourceLanguage
        let old: String
        let new: String
    }

    func testBodyEditsLeaveSwitchCaseAndCatchNodesRetained() throws {
        let samples = [
            Sample(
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
            Sample(
                path: "run.ts",
                language: .typescript,
                old: """
                function run(x: number): number {
                  switch (x) {
                    case 1:
                      sink(1);
                      break;
                    default:
                      sink(0);
                  }
                  try {
                    work();
                  } catch (error) {
                    log(error);
                  }
                  return x;
                }
                """,
                new: """
                function run(x: number): number {
                  switch (x) {
                    case 1:
                      sink(10);
                      break;
                    default:
                      sink(20);
                  }
                  try {
                    work();
                  } catch (error) {
                    report(error);
                  }
                  return x;
                }
                """
            ),
            Sample(
                path: "run.js",
                language: .javascript,
                old: """
                function run(x) {
                  switch (x) {
                    case 1:
                      sink(1);
                      break;
                    default:
                      sink(0);
                  }
                  try {
                    work();
                  } catch (error) {
                    log(error);
                  }
                  return x;
                }
                """,
                new: """
                function run(x) {
                  switch (x) {
                    case 1:
                      sink(10);
                      break;
                    default:
                      sink(20);
                  }
                  try {
                    work();
                  } catch (error) {
                    report(error);
                  }
                  return x;
                }
                """
            ),
            Sample(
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
            Sample(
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
        for sample in samples {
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
        let samples = [
            Sample(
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
            Sample(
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
            Sample(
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
            Sample(
                path: "run.go",
                language: .go,
                old: "package run\n\nfunc run(x int) {\n\tswitch x {\n\tcase 1:\n\t\tsink(1)\n\t}\n}\n",
                new: "package run\n\nfunc run(x int) {\n\tswitch  x /* subject */ {\n\tcase  1 /* one */ :\n\t\tsink(1)\n\t}\n}\n"
            )
        ]
        for sample in samples {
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
        let function = try onlyFunction(Sample(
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
        let samples = [
            Sample(
                path: "run.swift",
                language: .swift,
                old: "func run(x: Int) {\n    switch x {\n    case 1:\n        sink(1)\n    default:\n        break\n    }\n}\n",
                new: "func run(x: Int) {\n    switch (x) {\n    case 1:\n        sink(1)\n    default:\n        break\n    }\n}\n"
            ),
            Sample(
                path: "run.go",
                language: .go,
                old: "package run\n\nfunc run(x int) {\n\tswitch x {\n\tcase 1:\n\t\tsink(1)\n\t}\n}\n",
                new: "package run\n\nfunc run(x int) {\n\tswitch (x) {\n\tcase 1:\n\t\tsink(1)\n\t}\n}\n"
            )
        ]
        for sample in samples {
            let built = try BuiltSample(sample)
            let old = try XCTUnwrap(built.old.nodes.first { $0.label == "switch x" }, sample.path)
            let new = try XCTUnwrap(built.new.nodes.first { $0.label == "switch (x)" }, sample.path)
            let result = built.classifier.classify(old: old, new: new)
            XCTAssertEqual(result.state, .modified, sample.path)
            XCTAssertEqual(result.noise, .optionalSyntax, sample.path)
        }
    }

    /// A graph decoded from a report made before 0.4 lists a case, catch or switch construct as the node's only
    /// syntax. The node still compares only its header.
    func testNodesThatListTheirWholeConstructCompareTheirHeaders() throws {
        let built = try BuiltSample(Sample(
            path: "run.swift",
            language: .swift,
            old: """
            func run(x: Int) {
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
                }
            }
            """,
            new: """
            func run(x: Int) {
                switch x {
                case 1:
                    sink(2)
                default:
                    sink(0)
                }
                do {
                    try work()
                } catch let error as Failure {
                    report(error)
                }
            }
            """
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
        let function = try onlyFunction(Sample(
            path: "run.swift",
            language: .swift,
            old: """
            func run(x: Int) {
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
                }
            }
            """,
            new: """
            func run(x: Int) {
                switch x {
                case 2:
                    sink(1)
                default:
                    sink(0)
                }
                do {
                    try work()
                } catch let error as Timeout {
                    log(error)
                }
            }
            """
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
        let formatted = try onlyFunction(Sample(
            path: "run.swift", language: .swift, old: old,
            new: old.replacingOccurrences(of: "finish(x)", with: "finish(x /* last */)")
        ))
        let copies = formatted.nodes.filter { $0.new?.synthesis?.role == FlowNodeSynthesis.deferCopy }
        XCTAssertGreaterThan(copies.count, 1)
        XCTAssertTrue(copies.allSatisfy { $0.state == .modified && $0.noise == .formatting })

        let edited = try onlyFunction(Sample(
            path: "run.swift", language: .swift, old: old,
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

        init(_ sample: Sample) throws {
            let function = try HeaderNoiseTests.analyze(sample)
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

    private static func analyze(_ sample: Sample) throws -> FunctionFlowDelta {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: sample.path, revision: base, language: sample.language, text: sample.old),
                new: SourceSnapshot(path: sample.path, revision: target, language: sample.language, text: sample.new)
            )
        ]))
        return try XCTUnwrap(report.functionDeltas.first, sample.path)
    }

    private func onlyFunction(_ sample: Sample) throws -> FunctionFlowDelta {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            FileComparison(
                old: SourceSnapshot(path: sample.path, revision: base, language: sample.language, text: sample.old),
                new: SourceSnapshot(path: sample.path, revision: target, language: sample.language, text: sample.new)
            )
        ]))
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
