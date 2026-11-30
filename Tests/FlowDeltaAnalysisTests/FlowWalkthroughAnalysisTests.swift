import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

final class FlowWalkthroughAnalysisTests: XCTestCase {
    func testOnlyTheMovedCallRemainsVisibleWhenASequenceRotates() throws {
        for statements in [
            ["A()", "B()", "C()", "D()", "E()"],
            ["A()", "B(2)", "let c = C()", "D(c)", "obj.E()"]
        ] {
            let old = statements.map { "  \($0);" }.joined(separator: "\n")
            let new = (Array(statements.dropFirst()) + [statements[0]]).map { "  \($0)" }.joined(separator: "\n")
            let report = try analyze(
                path: "order.js",
                language: .javascript,
                old: "function order() {\n\(old)\n}",
                new: "function order() {\n\(new)\n}"
            )
            let function = try XCTUnwrap(report.functionDeltas.first)
            let nodes = function.nodes.filter { $0.new?.sourceRanges.isEmpty == false }
            let moved = try XCTUnwrap(nodes.first { $0.new?.label == "A()" })
            let hidden = Set(nodes.filter { $0.id != moved.id }.map(\.id))
            XCTAssertEqual(moved.old?.label, "A();")
            XCTAssertEqual(hidden.count, 4)
            XCTAssertEqual(FlowNoiseFilter.apply(.hideCosmetic, to: function).hiddenNodeIDs, hidden)
            let steps = FlowWalkthrough.steps(for: report, policy: .hideCosmetic)
            XCTAssertEqual(steps.filter { $0.narration.hasPrefix("Reorders") }.map(\.nodeIDs), [[moved.id]])
            XCTAssertTrue(steps.allSatisfy { hidden.isDisjoint(with: $0.nodeIDs) })
        }
    }

    func testLoopHeaderOnlyEditsHaveANodeAndAWalkthrough() throws {
        let longName = String(repeating: "index", count: 22)
        let fixtures: [(String, SourceLanguage, String, (String, String, String))] = [
            (
                "visit.js",
                .javascript,
                "function visit() { for (let i = 0; i < 4; i++) use(i); }",
                ("i = 0", "i = 1", "i = 1")
            ),
            (
                "visit.js",
                .javascript,
                "function visit() { for (let i = 0; i < 4; i++) use(i); }",
                ("i++", "i += 2", "i += 2")
            ),
            (
                "visit.ts",
                .typescript,
                "function visit(o: string[]) { for (const k in o) use(k); }",
                ("k in o", "k of o", "k of o")
            ),
            (
                "visit.py",
                .python,
                "def visit(items):\n    for v in items:\n        use(v)\n",
                ("v in items", "v in sorted(items)", "sorted(items)")
            ),
            (
                "visit.go",
                .go,
                "package p\nfunc visit(x int) { for x < 10 { use(x); x++ } }",
                ("x < 10", "x < 20", "x < 20")
            ),
            (
                "visit.js",
                .javascript,
                "function visit() { for (let \(longName) = 0; \(longName) < 4; i++) use(i); }",
                ("i++", "i += 2", "Changes the loop header")
            )
        ]
        for (path, language, old, (from, to, narration)) in fixtures {
            let new = old.replacingOccurrences(of: from, with: to)
            let report = try analyze(path: path, language: language, old: old, new: new)
            let function = try XCTUnwrap(report.functionDeltas.first)
            let node = try XCTUnwrap(function.nodes.first { $0.new?.kind == .condition })
            XCTAssertEqual(node.state, .modified, new)
            XCTAssertNil(node.noise)
            let range = try XCTUnwrap(node.new?.sourceRanges.first)
            let source = new as NSString
            XCTAssertTrue(source.substring(with: NSRange(range.utf16Range)).contains(to))
            XCTAssertFalse(source.substring(with: NSRange(range.utf16Range)).contains("use("))
            XCTAssertFalse(function.nodes.contains { $0.new?.label == "after loop" && $0.state == .modified })
            for policy in [FlowNoisePolicy.showAll, .hideCosmetic] {
                XCTAssertTrue(FlowWalkthrough.steps(for: report, policy: policy).contains {
                    $0.nodeIDs.contains(node.id) && $0.narration.contains(narration)
                }, new)
            }
        }
    }

    func testLoopLabelsPreserveKeywordsAndOnlyTheExecutableDelimiters() throws {
        let fixtures: [(String, SourceLanguage, String, (String, String, String, String))] = [
            (
                "loops.py",
                .python,
                "def run(items):\n    for v in items:\n        use(v)\n",
                ("v in items", "v in sorted(items)", "loop for v in items", "loop for v in sorted(items)")
            ),
            (
                "loops.py",
                .python,
                "def run(x):\n    while x:\n        x = step(x)\n",
                ("while x:", "while x > 0:", "loop while x", "loop while x > 0")
            ),
            (
                "loops.js",
                .javascript,
                "function run(x) { do { work(x); } while (x); }",
                ("while (x)", "while (x > 0)", "loop do … while (x)", "loop do … while (x > 0)")
            ),
            (
                "loops.js",
                .javascript,
                "function run() { for (let i = 0; i < 4; i++) use(i); }",
                ("i = 0", "i = 1", "loop for (let i = 0; i < 4; i++)", "loop for (let i = 1; i < 4; i++)")
            )
        ]
        for (path, language, old, (from, to, before, after)) in fixtures {
            let edited = old.replacingOccurrences(of: from, with: to)
            let report = try analyze(path: path, language: language, old: old, new: edited)
            let condition = try XCTUnwrap(report.functionDeltas.first?.nodes.first { $0.new?.kind == .condition })
            XCTAssertEqual(condition.old?.label, before)
            XCTAssertEqual(condition.new?.label, after)
            let step = try XCTUnwrap(FlowWalkthrough.steps(for: report, policy: .showAll).first {
                $0.nodeIDs.contains(condition.id)
            })
            XCTAssertTrue(step.narration.hasPrefix("Changes `\(before)` to `\(after)`"), step.narration)
            if before.hasPrefix("loop do") {
                let ranges = try XCTUnwrap(condition.new?.sourceRanges)
                XCTAssertEqual(ranges.count, 2)
                let trailing = try XCTUnwrap(ranges.first)
                XCTAssertEqual((edited as NSString).substring(with: NSRange(trailing.utf16Range)), "while (x > 0);")
            }
        }
    }

    func testRetainedDataEdgesIgnoreCosmeticChangesAndReportRealDefinitions() throws {
        let old = """
        function f(a, b) {
            let total=a+b;
            use(total);
            save(total);
            return 1;
        }
        """
        for (definition, noise) in [("total = a + b;", FlowNoiseLevel.formatting), ("total=a+b", .optionalSyntax)] {
            let new = old.replacingOccurrences(of: "total=a+b;", with: definition)
                .replacingOccurrences(of: "return 1", with: "return 2")
            let report = try analyze(path: "f.js", language: .javascript, old: old, new: new)
            let function = try XCTUnwrap(report.functionDeltas.first)
            XCTAssertTrue(function.nodes.contains { $0.new?.label.contains(definition) == true && $0.noise == noise })
            let readers = function.nodes.filter { ["use(total);", "save(total);"].contains($0.new?.label ?? "") }
            XCTAssertEqual(readers.count, 2)
            XCTAssertTrue(readers.allSatisfy { $0.state == .retained && $0.causality.isEmpty })
        }
        let changed = try analyze(
            path: "f.js",
            language: .javascript,
            old: old,
            new: old.replacingOccurrences(of: "total=a+b", with: "total=a-b")
        )
        let function = try XCTUnwrap(changed.functionDeltas.first)
        let reader = try XCTUnwrap(function.nodes.first { $0.new?.label == "use(total);" })
        XCTAssertEqual(reader.state, .affected)
        XCTAssertTrue(reader.causality.contains { $0.basis == .data })
    }

    func testReorderedBlockInteriorRemainsInTheWalkthroughUnderHideCosmetic() throws {
        let report = try analyze(
            path: "order.js",
            language: .javascript,
            old: """
            function order() {
                const stamp = 1;
                sink("bravo");
                box.close();
                total += 2;
                counter++;
                flush(data, result);
                cleanup();
            }
            """,
            new: """
            function order() {
                total += 2;
                counter++;
                flush(data, result);
                const stamp = 1;
                sink("bravo")
                box.close();
                cleanup()
            }
            """
        )
        let function = try XCTUnwrap(report.functionDeltas.first)
        let moved = try XCTUnwrap(function.nodes.first { $0.new?.label == "sink(\"bravo\")" })
        let cleanup = try XCTUnwrap(function.nodes.first { $0.new?.label == "cleanup()" })
        XCTAssertEqual(moved.noise, .optionalSyntax)
        let retainedEdges = function.edges.filter { $0.state == .retained }
        let retainedIncoming = retainedEdges.contains { $0.new?.target == moved.new?.id }
        let retainedOutgoing = retainedEdges.contains { $0.new?.source == moved.new?.id }
        XCTAssertTrue(retainedIncoming && retainedOutgoing)
        let filtered = FlowNoiseFilter.apply(.hideCosmetic, to: function)
        XCTAssertEqual(filtered.hiddenNodeIDs, [cleanup.id])
        XCTAssertEqual(FlowNoiseFilter.hiddenNodeCount(.hideCosmetic, in: report), 1)
        XCTAssertEqual(filtered.function.nodes.first { $0.id == moved.id }?.state, .modified)
        let step = try XCTUnwrap(FlowWalkthrough.steps(for: report, policy: .hideCosmetic).first {
            $0.kind == .controlFlow && $0.narration.hasPrefix("Reorders")
        })
        XCTAssertTrue(step.nodeIDs.contains(moved.id))
        XCTAssertFalse(step.nodeIDs.contains(cleanup.id))
    }

    func testDeclarationAndEdgeOnlyChangesHaveAnchoredSteps() throws {
        let header = try analyze(
            path: "load.py",
            language: .python,
            old: "def load():\n    return 1\n",
            new: "async def load():\n    return 1\n"
        )
        let headerSteps = FlowWalkthrough.steps(for: header, policy: .hideCosmetic)
        XCTAssertEqual(headerSteps.map(\.kind), [.declaration])
        XCTAssertNotNil(headerSteps.first?.entityID)

        let reordered = try analyze(
            path: "order.js",
            language: .javascript,
            old: "function order() { first(); second(); }",
            new: "function order() { second(); first(); }"
        )
        let edgeSteps = FlowWalkthrough.steps(for: reordered, policy: .hideCosmetic)
        XCTAssertEqual(edgeSteps.map(\.kind), [.controlFlow])
        XCTAssertEqual(edgeSteps.first?.edgeIDs?.count, 6)
    }

    func testOverloadsEachGetOneSourceBackedStepEvenWithACollidingHostOrder() throws {
        let report = try analyze(
            path: "value.swift",
            language: .swift,
            old: nil,
            new: "func value() -> Int { return 1 }\nfunc value() -> String { return \"one\" }\n"
        )
        let order = report.functionDeltas.map(\.id)
        XCTAssertEqual(Set(order).count, 1, "The legacy function IDs collide")
        let steps = FlowWalkthrough.steps(for: report, policy: .showAll, functionOrder: order)
        XCTAssertEqual(Set(steps.map(\.id)).count, 2)
        XCTAssertEqual(Set(steps.compactMap(\.entityID)).count, 2)
        XCTAssertEqual(Set(steps.map(\.narration)), ["Adds `return 1`", "Adds `return \"one\"`"])
    }

    private func analyze(
        path: String, language: SourceLanguage, old: String?, new: String
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [FileComparison(
            old: old.map { SourceSnapshot(path: path, revision: base, language: language, text: $0) },
            new: SourceSnapshot(path: path, revision: target, language: language, text: new)
        )]))
    }

    func testAnInsertedGuardIsOneStepThatNamesWhatItAffects() throws {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let file = FileComparison(
            old: SourceSnapshot(path: "Cart.swift", revision: base, language: .swift, text: """
            func total(items: [Int]) -> Int {
                var sum = 0
                for item in items { sum += item }
                return sum
            }
            """),
            new: SourceSnapshot(path: "Cart.swift", revision: target, language: .swift, text: """
            func total(items: [Int]) -> Int {
                guard items.isEmpty == false else { return 0 }
                var sum = 0
                for item in items { sum += item }
                return sum
            }
            """)
        )
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [file]))
        let steps = FlowWalkthrough.steps(for: report, policy: .hideCosmetic)
        let first = try XCTUnwrap(steps.first)
        XCTAssertTrue(first.narration.hasPrefix("Adds `guard items.isEmpty == false"), first.narration)
        XCTAssertTrue(first.narration.contains("by control"), first.narration)
        XCTAssertFalse(first.affectedNodeIDs.isEmpty)
        XCTAssertTrue(first.functionName.hasPrefix("total"))
    }
}
